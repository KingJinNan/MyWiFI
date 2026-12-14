import AppKit
import CoreAudio

private let example = ["ip":"192.0.2.12", "mask":"255.255.255.0", "gateway":"192.0.2.1", "dns":"192.0.2.53"]
private func fixture(live: Profile = example) -> NetworkState {
    NetworkState(id:"fixture", name:"测试 Wi-Fi", ipv4:["ConfigMethod":"DHCP", "DHCPClientID":"fixture"],
                 dns:["SearchDomains":["example.test"]], live:live)
}

private func testChanges() throws {
    let before = fixture()
    let manual = try Change(plan: core(["action":"fixed", "profile":example]), before: before)
    precondition(manual.ipv4["DHCPClientID"] as? String == "fixture")
    precondition(manual.dns?["SearchDomains"] as? [String] == ["example.test"])
    precondition(manual.dns?["ServerAddresses"] as? [String] == ["192.0.2.53"])
    let after = NetworkState(id:before.id, name:before.name, ipv4:manual.ipv4, dns:manual.dns, live:before.live)
    precondition(!before.matches(after))
    let auto = try Change(plan: core(["action":"automatic"]), before: after)
    precondition(NSDictionary(dictionary:auto.ipv4).isEqual(to:before.ipv4))
    precondition(NSDictionary(dictionary:auto.dns!).isEqual(to:before.dns!))
}

private func testTransactionFailures() {
    for failed in ["none", "stage", "commit", "apply", "restore"] {
        var calls: [String] = []
        func step(_ name: String) throws {
            let first = !calls.contains(name)
            calls.append(name)
            if first && (failed == name || (failed == "restore" && name == "apply")) {
                throw WiFiError(name)
            }
        }
        do {
            try transact(stage:{try step("stage")}, commit:{try step("commit")},
                         apply:{try step("apply")}, restore:{try step("restore")})
            precondition(failed == "none")
        } catch { precondition(failed != "none") }
        let expected = [
            "none":["stage","commit","apply"], "stage":["stage"], "commit":["stage","commit"],
            "apply":["stage","commit","apply","restore","commit","apply"],
            "restore":["stage","commit","apply","restore"]
        ]
        precondition(calls == expected[failed])
    }
}

private func testReports() throws {
    let json = #"{"ip":"192.0.2.4","health":{"score":0,"grade":"较差"},"type":{"verdict":"hosting"}}"#
    let text = try JSONDecoder().decode(IPReport.self, from:Data(json.utf8)).summary()
    precondition(text.contains("192.0.2.4") && text.contains("0/100") && text.contains("机房"))
    let empty = try JSONDecoder().decode(IPReport.self, from:Data("{}".utf8))
    precondition((try? empty.summary()) == nil)
}

private final class FakeNetwork {
    private let lock = NSLock()
    private var state = fixture()
    private(set) var writes = 0
    func read() -> NetworkState { lock.withLock { state } }
    func write(_ plan: Values, _ expected: NetworkState) throws {
        try lock.withLock {
            precondition(expected.matches(state))
            let next = try Change(plan:plan, before:state)
            state = NetworkState(id:state.id, name:state.name, ipv4:next.ipv4, dns:next.dns, live:state.live)
            writes += 1
        }
    }
}

private final class FakeSurge {
    private let lock = NSLock()
    private var mode = SurgeMode.rule
    private var rejectChanges = false
    private var process: pid_t?
    private var commands = 0
    private var featureResponse = "  enhanced-mode: Off\n  system-proxy: Off\n"

    func rejectUpdates() { lock.withLock { rejectChanges = true } }
    func runningPID() -> pid_t? { lock.withLock { process } }
    func setProcess(_ pid: pid_t?) { lock.withLock { process = pid } }
    func commandCount() -> Int { lock.withLock { commands } }
    func setFeatureResponse(_ response: String) { lock.withLock { featureResponse = response } }

    func run(_ arguments: [String]) throws -> String {
        try lock.withLock {
            commands += 1
            if arguments == ["mode", "get"] { return "Mode: \(mode.rawValue)\n" }
            if arguments == ["feature", "list"] { return featureResponse }
            if arguments.count == 4, arguments.prefix(2) == ["feature", "set"], ["on", "off"].contains(arguments[3]) {
                if rejectChanges { throw WiFiError("Simulated change failure.") }
                let state = arguments[3] == "on" ? "On" : "Off"
                featureResponse = featureResponse.split(separator:"\n").map { line in
                    line.trimmingCharacters(in:.whitespaces).hasPrefix(arguments[2] + ":") ? "\(arguments[2]): \(state)" : String(line)
                }.joined(separator:"\n") + "\n"
                return ""
            }
            guard arguments.count == 3, arguments.prefix(2) == ["mode", "set"],
                  let requested = SurgeMode(rawValue: arguments[2]) else {
                throw WiFiError("Unexpected Surge command.")
            }
            if rejectChanges { throw WiFiError("Simulated change failure.") }
            mode = requested
            return ""
        }
    }
}

private func testSpeakerSelection() {
    let internalSpeaker = BuiltInSpeakerMute.speakerSource
    let headphones: UInt32 = 0x6864706e
    let builtIn = kAudioDeviceTransportTypeBuiltIn
    precondition(BuiltInSpeakerMute.isDedicatedSpeaker(transport:builtIn, sources:[internalSpeaker],
                                                       selected:internalSpeaker, hasJack:false))
    for transport in [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeDisplayPort] {
        precondition(!BuiltInSpeakerMute.isDedicatedSpeaker(transport:transport, sources:[internalSpeaker],
                                                            selected:internalSpeaker, hasJack:false))
    }
    precondition(!BuiltInSpeakerMute.isDedicatedSpeaker(transport:builtIn, sources:[headphones],
                                                        selected:headphones, hasJack:true))
    precondition(!BuiltInSpeakerMute.isDedicatedSpeaker(transport:builtIn, sources:[internalSpeaker, headphones],
                                                        selected:internalSpeaker, hasJack:false))
    precondition(!BuiltInSpeakerMute.isDedicatedSpeaker(transport:builtIn, sources:[internalSpeaker],
                                                        selected:internalSpeaker, hasJack:true))
}

private func testProcessOutput() throws {
    let shell = URL(fileURLWithPath:"/bin/sh")
    // More than a pipe buffer (64 KiB) of output must not stall the command.
    let large = try runProcess(shell, ["-c", "head -c 200000 /dev/zero | tr '\\0' a"], timeout:5)
    precondition(large?.status == 0 && large?.output.count == 200_000)
    let failed = try runProcess(shell, ["-c", "exit 3"], timeout:5)
    precondition(failed?.status == 3)
    let stalled = try runProcess(shell, ["-c", "sleep 5"], timeout:0.2)
    precondition(stalled == nil)
}

@MainActor
private func testAutomaticAudio() {
    let suite = "mywifi.audio.tests." + UUID().uuidString
    let defaults = UserDefaults(suiteName:suite)!
    defer { defaults.removePersistentDomain(forName:suite) }
    var closed = false
    var onBattery = false
    var mutedUpdates: [Bool] = []
    var speakerMuted = false
    var onLidChanged: (@MainActor (Bool) -> Void)?
    var onPowerChanged: (@MainActor (Bool) -> Void)?
    var outputSupported = true
    func makeController() -> AutomaticAudio {
        AutomaticAudio(defaults:defaults, sources:[
            .lid: .init(read:{ closed }, observe:{ callback in
                onLidChanged = callback
                return NSObject()
            }),
            .battery: .init(read:{ onBattery }, observe:{ callback in
                onPowerChanged = callback
                return NSObject()
            })
        ], readMuted:{ speakerMuted }, writeMuted:{ muted in
            guard outputSupported else { throw WiFiError(BuiltInSpeakerMute.unavailable) }
            mutedUpdates.append(muted)
            speakerMuted = muted
        })
    }

    let audio = makeController()
    precondition(!audio.isMonitoring && onLidChanged == nil && onPowerChanged == nil)
    audio.setEnabled(true, for:.lid)
    audio.setEnabled(true, for:.battery)
    precondition(audio.isMonitoring && mutedUpdates.isEmpty)
    closed = true
    onLidChanged?(true)
    onBattery = true
    onPowerChanged?(true)
    precondition(mutedUpdates == [true])
    closed = false
    onLidChanged?(false)
    precondition(mutedUpdates == [true])
    outputSupported = false
    onBattery = false
    onPowerChanged?(false)
    precondition(mutedUpdates == [true] && audio.outputIssue == BuiltInSpeakerMute.unavailable)
    outputSupported = true
    audio.sync() // Wake or refresh retries a failed unmute.
    precondition(mutedUpdates == [true, false] && audio.outputIssue == nil)
    audio.setEnabled(false, for:.lid)
    onBattery = true
    onPowerChanged?(true)
    precondition(mutedUpdates == [true, false, true])

    // A relaunch keeps the mute it already applied instead of writing it again.
    let relaunched = makeController()
    precondition(relaunched.isEnabled(.battery) && !relaunched.isEnabled(.lid))
    precondition(mutedUpdates == [true, false, true])
    relaunched.setEnabled(false, for:.battery)
    precondition(mutedUpdates == [true, false, true, false])
    precondition(!makeController().isMonitoring)

    // A mute the user set before the rule triggered survives the rule clearing.
    let manual = makeController()
    speakerMuted = true
    manual.setEnabled(true, for:.lid)
    closed = true
    onLidChanged?(true)
    closed = false
    onLidChanged?(false)
    precondition(speakerMuted && mutedUpdates == [true, false, true, false])

    // Quitting hands back the speaker as it was before automatic mute.
    speakerMuted = false
    closed = true
    onLidChanged?(true)
    manual.stop()
    precondition(!speakerMuted && !manual.isMonitoring && manual.isEnabled(.lid) == false)
    precondition(mutedUpdates == [true, false, true, false, true, false])

    // After a forced quit while muted, the next launch releases the leftover mute.
    _ = makeController()
    precondition(speakerMuted)
    closed = false
    let recovered = makeController()
    precondition(!speakerMuted && recovered.isEnabled(.lid))
    precondition(mutedUpdates == [true, false, true, false, true, false, true, false])
}

@MainActor
private func testWindow() async throws {
    _ = NSApplication.shared
    let suite = "mywifi.tests." + UUID().uuidString
    let defaults = UserDefaults(suiteName:suite)!
    defer { defaults.removePersistentDomain(forName:suite) }
    let fake = FakeNetwork()
    let fakeSurge = FakeSurge()
    let surge = SurgeClient(run:fakeSurge.run, runningPID:fakeSurge.runningPID)
    let inactive = AutomaticAudio.Source(read:{ false }, observe:{ _ in NSObject() })
    let audio = AutomaticAudio(defaults:defaults, sources:[.lid:inactive, .battery:inactive], writeMuted:{ _ in
        preconditionFailure("Opening the window must not change mute.")
    })
    let ui = WiFiWindow(defaults:defaults, read:fake.read, write:fake.write, surge:surge, automaticAudio:audio)
    let view = ui.window.contentView!
    func descendants(_ node: NSView) -> [NSView] { [node] + node.subviews.flatMap(descendants) }
    let controls = descendants(view)
    let badges = controls.compactMap { $0 as? SurgeFeatureBadge }
    precondition(badges.count == 2)
    func expectGray(_ badge: SurgeFeatureBadge) {
        precondition(badge.fillColor == .quaternaryLabelColor)
        let views = descendants(badge)
        precondition(views.compactMap { $0 as? NSTextField }.first?.textColor == .secondaryLabelColor)
        precondition(views.compactMap { $0 as? NSImageView }.first?.contentTintColor == .tertiaryLabelColor)
    }
    let picker = controls.compactMap { $0 as? NSSegmentedControl }.first!
    func waitForSurge() async throws {
        for _ in 0..<150 where !picker.isEnabled { try await Task.sleep(nanoseconds:10_000_000) }
        precondition(picker.isEnabled)
    }
    let ip = controls.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.stringValue == example["ip"] }!
    func inputField(_ name: String, in nodes: [NSView]) -> NSTextField {
        nodes.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.accessibilityLabel() == name }!
    }
    let primary = inputField("首选 DNS", in:controls)
    let secondary = inputField("备用 DNS", in:controls)
    let switches = controls.compactMap { $0 as? NSSwitch }
    let mode = switches.first { $0.accessibilityLabel() == "自动获取地址、网关和 DNS" }!
    let lidMute = switches.first { $0.accessibilityLabel() == "合盖静音" }!
    let batteryMute = switches.first { $0.accessibilityLabel() == "电池供电时静音" }!
    func button(_ title: String) -> NSButton { controls.compactMap { $0 as? NSButton }.first { $0.title == title }! }
    func click(_ c: NSControl) {
        precondition(c.isEnabled)
        precondition(NSApp.sendAction(c.action!, to:c.target, from:c))
    }
    func waitForWriter() async throws {
        for _ in 0..<150 where !mode.isEnabled { try await Task.sleep(nanoseconds:10_000_000) }
        precondition(mode.isEnabled)
    }

    precondition(mode.state == .on && fake.writes == 0)
    let labels = controls.compactMap { $0 as? NSTextField }
    precondition(labels.contains { $0.stringValue == "自动静音已关闭" })
    ui.window.orderBack(nil)
    for (toggle, trigger) in [(lidMute, AutomaticAudio.Trigger.lid), (batteryMute, .battery)] {
        precondition(toggle.state == .off && !audio.isEnabled(trigger))
        toggle.state = .on
        click(toggle)
        precondition(toggle.state == .on && audio.isEnabled(trigger))
        let feedback = labels.first { $0.stringValue == "规则已开启，等待条件满足" }!
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        precondition((feedback.layer?.animation(forKey:"stateFeedback") != nil) == !reduceMotion)
        let images = controls.compactMap { $0 as? NSImageView }
        precondition(images.contains { $0.layer?.animation(forKey:"ruleFeedback") != nil } == !reduceMotion)
        toggle.state = .off
        click(toggle)
        precondition(toggle.state == .off && !audio.isEnabled(trigger))
    }
    ui.window.orderOut(nil)
    for (name, value) in [("当前IPv4 地址", "192.0.2.12"), ("当前子网掩码", "255.255.255.0"),
                          ("当前默认网关", "192.0.2.1"), ("当前首选 DNS", "192.0.2.53"), ("当前备用 DNS", "—")] {
        precondition(labels.contains { $0.accessibilityLabel() == name && $0.stringValue == value })
    }
    func expectSurgeStopped() {
        precondition(!picker.isEnabled && picker.selectedSegment == -1)
        precondition(labels.contains { $0.stringValue == SurgeClient.stoppedMessage })
    }
    expectSurgeStopped()
    badges.forEach(expectGray)
    precondition((try? surge.read()) == nil && fakeSurge.commandCount() == 0)
    fakeSurge.setProcess(101)
    ui.reloadSurge()
    precondition(!picker.isEnabled && picker.selectedSegment == -1)
    try await waitForSurge()
    precondition(picker.selectedSegment == -1)
    badges.forEach(expectGray)
    precondition(badges.allSatisfy { $0.isInteractive && $0.toolTip == "已关闭，点击开启" })
    precondition(labels.contains { $0.stringValue.contains("均已关闭。已配置「规则判定」") })
    picker.selectedSegment = 2
    click(picker)
    precondition(picker.selectedSegment == -1)
    picker.selectedSegment = 0
    click(picker)
    try await waitForSurge()
    precondition(picker.selectedSegment == -1)
    precondition(labels.contains { $0.stringValue.contains("已配置「直接连接」") })
    fakeSurge.setFeatureResponse("system-proxy: On\nenhanced-mode: Off\n")
    ui.reloadSurge()
    try await waitForSurge()
    let proxy = badges.first { $0.feature == .systemProxy }!
    let enhanced = badges.first { $0.feature == .enhancedMode }!
    precondition(proxy.fillColor != .quaternaryLabelColor && proxy.toolTip == "已开启，点击关闭")
    expectGray(enhanced)

    // Clicking a badge switches that Surge feature, then reads the real state back.
    precondition(enhanced.accessibilityPerformPress())
    precondition(!enhanced.isInteractive && !proxy.isInteractive && !picker.isEnabled)
    precondition(labels.contains { $0.stringValue == "正在开启「增强模式」…" })
    try await waitForSurge()
    precondition(enhanced.enabled == true && enhanced.toolTip == "已开启，点击关闭")
    precondition(proxy.accessibilityPerformPress())
    try await waitForSurge()
    precondition(proxy.enabled == false && enhanced.enabled == true)
    precondition(labels.contains { $0.stringValue.hasPrefix("当前为「直接连接」") })
    for (index, expected) in SurgeMode.allCases.enumerated() {
        picker.selectedSegment = index
        click(picker)
        try await waitForSurge()
        let actual = try surge.read()
        precondition(actual == expected && picker.selectedSegment == index)
    }
    fakeSurge.rejectUpdates()
    picker.selectedSegment = 0
    click(picker)
    try await waitForSurge()
    precondition(picker.selectedSegment == 2)
    precondition(labels.contains { $0.stringValue.contains("切换未生效") })
    precondition(proxy.accessibilityPerformPress())
    try await waitForSurge()
    precondition(proxy.enabled == false && labels.contains { $0.stringValue.hasPrefix("未能开启「系统代理」") })
    let previousCommands = fakeSurge.commandCount()
    fakeSurge.setProcess(nil)
    ui.reloadSurge()
    expectSurgeStopped()
    badges.forEach(expectGray)
    precondition(badges.allSatisfy { !$0.isInteractive && !$0.accessibilityPerformPress() })
    precondition(fakeSurge.commandCount() == previousCommands)
    fakeSurge.setProcess(102)
    ui.reloadSurge()
    try await waitForSurge()
    precondition(picker.selectedSegment == 2)
    precondition(fake.writes == 0)
    view.layoutSubtreeIfNeeded()
    let firstDNS = primary.convert(primary.bounds, to:view)
    let secondDNS = secondary.convert(secondary.bounds, to:view)
    let address = ip.convert(ip.bounds, to:view)
    let currentAddress = labels.first { $0.accessibilityLabel() == "当前IPv4 地址" }!
    precondition(currentAddress.convert(currentAddress.bounds, to:view).maxX < address.minX)
    for name in ["IPv4 地址", "子网掩码", "默认网关", "首选 DNS", "备用 DNS"] {
        let current = labels.first { $0.accessibilityLabel() == "当前" + name }!
        let editor = inputField(name, in:controls)
        let currentFrame = current.convert(current.bounds, to:view)
        let editorFrame = editor.convert(editor.bounds, to:view)
        precondition(abs(currentFrame.midY - editorFrame.midY) <= 2)
        precondition(currentFrame.maxX < editorFrame.minX)
    }
    precondition(address.maxX > view.bounds.maxX - 40)
    precondition(view.isFlipped ? firstDNS.maxY < secondDNS.minY : secondDNS.maxY < firstDNS.minY)
    for field in [firstDNS, secondDNS] {
        precondition(abs(field.minX - address.minX) <= 1 && abs(field.maxX - address.maxX) <= 1)
    }
    precondition(primary.stringValue == example["dns"] && secondary.stringValue.isEmpty)
    ip.stringValue = "wrong"
    click(mode)
    precondition(mode.state == .on && fake.writes == 0)
    precondition(labels.contains { $0.stringValue.contains("请填写有效的 Wi-Fi IPv4 地址") })
    ip.stringValue = example["ip"]!
    click(mode)
    try await waitForWriter()
    precondition(mode.state == .off && fake.writes == 1)
    precondition(fake.read().ipv4["Addresses"] as? [String] == [example["ip"]!])
    precondition(defaults.dictionary(forKey:"fixedProfile.fixture")?["ip"] as? String == example["ip"])
    click(mode)
    try await waitForWriter()
    precondition(mode.state == .on && fake.writes == 2)

    ip.stringValue = "192.0.2.41"
    secondary.stringValue = "2001:db8::53"
    click(button("只保存"))
    precondition(fake.writes == 2)
    ip.stringValue = "192.0.2.42"
    click(mode)
    try await waitForWriter()
    precondition(mode.state == .off && fake.read().ipv4["Addresses"] as? [String] == ["192.0.2.42"])
    precondition(fake.read().dns?["ServerAddresses"] as? [String] == ["192.0.2.53", "2001:db8::53"])
    precondition(labels.contains { $0.accessibilityLabel() == "当前首选 DNS" && $0.stringValue == "192.0.2.53" })
    precondition(labels.contains { $0.accessibilityLabel() == "当前备用 DNS" && $0.stringValue == "2001:db8::53" })
    click(mode)
    try await waitForWriter()
    precondition(mode.state == .on && fake.read().dns?["ServerAddresses"] == nil)
    precondition(ip.stringValue == "192.0.2.42")
    click(button("填入当前网络值"))
    precondition(ip.stringValue == example["ip"])
    precondition(primary.stringValue == example["dns"] && secondary.stringValue.isEmpty)
    ui.refresh()
    precondition(ip.stringValue == example["ip"])
    ip.stringValue = "wrong"
    click(button("保存并应用固定配置"))
    precondition(fake.writes == 4 && mode.state == .on)
    var restoredState = fake.read()
    let reopened = WiFiWindow(defaults:defaults, read:{ restoredState }, write:fake.write, surge:surge)
    let restored = descendants(reopened.window.contentView!).compactMap { $0 as? NSTextField }
    precondition(restored.contains { $0.isEditable && $0.stringValue == "192.0.2.42" })
    precondition(inputField("备用 DNS", in:restored).stringValue == "2001:db8::53")

    // Older profiles may contain more than two servers in a single ordered string.
    var legacy = example
    legacy["dns"] = "192.0.2.53, 2001:db8::53, 192.0.2.54"
    defaults.set(legacy, forKey:"fixedProfile.fixture")
    ui.refresh(keepEdits:false)
    precondition(primary.stringValue == "192.0.2.53" && secondary.stringValue == "2001:db8::53, 192.0.2.54")
    click(button("只保存"))
    precondition(defaults.dictionary(forKey:"fixedProfile.fixture")?["dns"] as? String == legacy["dns"])

    let restoredPicker = descendants(reopened.window.contentView!).compactMap { $0 as? NSSegmentedControl }.first!
    for _ in 0..<150 where !restoredPicker.isEnabled { try await Task.sleep(nanoseconds:10_000_000) }
    precondition(restoredPicker.isEnabled)
    let content = reopened.window.contentView!
    content.layoutSubtreeIfNeeded()
    for ctrl in descendants(content).compactMap({ $0 as? NSControl }) where !ctrl.isHidden {
        let rect = ctrl.convert(ctrl.bounds, to:content)
        precondition(content.bounds.insetBy(dx:-1,dy:-1).contains(rect), "Control outside window: \(rect)")
        precondition(rect.width > 0 && rect.height > 0)
    }
    if let path = ProcessInfo.processInfo.environment["MYWIFI_TEST_PREVIEW"],
       let frame = content.superview {
        reopened.window.orderBack(nil)
        frame.layoutSubtreeIfNeeded()
        if let bitmap = frame.bitmapImageRepForCachingDisplay(in:frame.bounds) {
            frame.cacheDisplay(in:frame.bounds, to:bitmap)
            try bitmap.representation(using:.png, properties:[:])?.write(to:URL(fileURLWithPath:path))
        }
        reopened.window.orderOut(nil)
    }

    var longDNS = example
    let ipv6 = "2001:0db8:1234:5678:abcd:ef01:2345:6789"
    longDNS["dns"] = "192.0.2.53, " + ipv6 + ", 2001:db8::53"
    restoredState = fixture(live:longDNS)
    reopened.refresh(keepEdits:false)
    reopened.window.setContentSize(reopened.window.contentMinSize)
    content.layoutSubtreeIfNeeded()
    let scroll = content as! NSScrollView
    let document = scroll.documentView!
    let backup = restored.first { $0.accessibilityLabel() == "当前备用 DNS" }!
    precondition(backup.stringValue == ipv6 + "\n2001:db8::53")
    let backupFrame = backup.convert(backup.bounds, to:document)
    let measured = backup.cell!.cellSize(forBounds:NSRect(x:0, y:0, width:backup.bounds.width,
                                                          height:.greatestFiniteMagnitude))
    precondition(backupFrame.height + 1 >= measured.height)
    let detectButton = descendants(document).compactMap { $0 as? NSButton }.first { $0.title == "开始检测" }!
    let detectFrame = detectButton.convert(detectButton.bounds, to:document)
    precondition(document.bounds.maxX - detectFrame.maxX < 40)
    precondition(document.frame.height > scroll.contentView.bounds.height)
    document.scrollToVisible(detectFrame)
    precondition(scroll.documentVisibleRect.contains(detectFrame))
}

@main
struct NetworkTests {
    @MainActor static func main() async throws {
        try testChanges()
        testTransactionFailures()
        try testReports()
        testSpeakerSelection()
        try testProcessOutput()
        testAutomaticAudio()
        try await testWindow()
        print("PASS: network changes, rollback, IP reports, speaker isolation, process output, automatic mute and native window workflow")
        if CommandLine.arguments.contains("--live-read") {
            let state = try readNetwork()
            let view = try state.inspect(saved:nil)
            precondition(view["mode"] is String)
            print("PASS: read local Wi-Fi service and configuration")
            let summary = try await detectExit()
            precondition(!summary.isEmpty)
            print("PASS: live ipx.al report parsed")
        }
        if CommandLine.arguments.contains("--surge-read") {
            print("PASS: read local Surge mode (\(try SurgeClient().read().title))")
        }
        if CommandLine.arguments.contains("--lid-read") {
            guard let closed = readLidClosed() else { throw WiFiError("无法读取 Mac 的盖板状态。") }
            let observation = try LidObservation.start { _ in }
            withExtendedLifetime(observation) {
                print("PASS: registered native lid notifications, lid closed: \(closed)")
            }
        }
        if CommandLine.arguments.contains("--power-read") {
            guard let onBattery = readOnBattery(), BuiltInSpeakerMute.device() != nil else {
                throw WiFiError("无法读取供电状态或独立识别内置扬声器。")
            }
            let observation = try PowerObservation.start { _ in }
            withExtendedLifetime(observation) {
                print("PASS: registered power-source notifications, on battery: \(onBattery)")
                print("PASS: found dedicated built-in speaker mute control")
            }
        }
    }
}
