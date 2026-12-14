import AppKit
import QuartzCore

@MainActor
final class SurgeFeatureBadge: NSBox {
    private let caption: NSTextField
    private let dot = NSImageView()
    let feature: SurgeFeature
    private(set) var enabled: Bool?
    /// Called with the requested state when the user clicks an interactive badge.
    var onToggle: ((SurgeFeature, Bool) -> Void)?
    var isInteractive = false {
        didSet {
            guard isInteractive != oldValue else { return }
            alphaValue = isInteractive ? 1 : 0.6
            window?.invalidateCursorRects(for: self)
            update(enabled)
        }
    }

    init(_ feature: SurgeFeature) {
        self.feature = feature
        caption = NSTextField(labelWithString: feature.title)
        super.init(frame: .zero)
        dot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
        boxType = .custom
        titlePosition = .noTitle
        cornerRadius = 10
        borderWidth = 0
        contentViewMargins = .zero
        let labelRow = NSStackView(views: [dot, caption])
        labelRow.spacing = 5
        labelRow.alignment = .centerY
        labelRow.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        contentView = content
        content.addSubview(labelRow)
        dot.symbolConfiguration = .init(pointSize: 6, weight: .regular)
        caption.font = .systemFont(ofSize: 12, weight: .medium)
        caption.setAccessibilityElement(false)
        dot.setAccessibilityElement(false)
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilityLabel(feature.title)
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(clicked)))
        alphaValue = 0.6
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 20),
            widthAnchor.constraint(equalTo: labelRow.widthAnchor, constant: 18),
            labelRow.centerXAnchor.constraint(equalTo: centerXAnchor),
            labelRow.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        update(nil)
    }

    required init?(coder: NSCoder) { nil }

    func update(_ enabled: Bool?) {
        self.enabled = enabled
        let active = enabled == true
        fillColor = active ? .controlAccentColor.withAlphaComponent(0.14) : .quaternaryLabelColor
        caption.textColor = active ? .labelColor : .secondaryLabelColor
        dot.contentTintColor = active ? .controlAccentColor : .tertiaryLabelColor
        let state = enabled.map { $0 ? "已开启" : "已关闭" } ?? "状态未确认"
        setAccessibilityValue(enabled.map { $0 ? 1 : 0 })
        setAccessibilityEnabled(isInteractive)
        toolTip = isInteractive ? "\(state)，点击\(active ? "关闭" : "开启")" : state
    }

    @objc private func clicked() { _ = accessibilityPerformPress() }

    override func accessibilityPerformPress() -> Bool {
        guard isInteractive, let enabled else { return false }
        onToggle?(feature, !enabled)
        return true
    }

    override func resetCursorRects() {
        if isInteractive { addCursorRect(bounds, cursor: .pointingHand) }
    }
}

private final class DashboardDocument: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class WiFiWindow: NSObject, NSTextFieldDelegate {
    let window = NSWindow(contentRect: NSMakeRect(0, 0, 840, 550),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    private let document = DashboardDocument()
    private let mode = NSSwitch()
    private let status = NSTextField(labelWithString: "")
    private let networkDetails = NSStackView()
    private var networkValues: [String: NSTextField] = [:]
    private let surgePicker = NSSegmentedControl(labels: SurgeMode.allCases.map(\.title),
                                                  trackingMode: .selectOne, target: nil, action: nil)
    private let surgeStatus = NSTextField(wrappingLabelWithString: "")
    private let surgeBadges = SurgeFeature.allCases.map(SurgeFeatureBadge.init)
    private let lidMute = NSSwitch()
    private let batteryMute = NSSwitch()
    private let audioStatus = NSTextField(wrappingLabelWithString: "")
    private let note = NSTextField(wrappingLabelWithString: "")
    private let result = NSTextField(wrappingLabelWithString: "")
    private let speakerIcon = NSImageView()
    private let save = NSButton()
    private let apply = NSButton()
    private let importValues = NSButton()
    private let detect = NSButton()
    private var fields: [String: NSTextField] = [:]
    private lazy var secondaryDNS = input("备用 DNS", "备用 DNS（可选）")
    private let defaults: UserDefaults
    private let read: () throws -> NetworkState
    private let write: (Values, NetworkState) throws -> Void
    private let surge: SurgeClient
    private let automaticAudio: AutomaticAudio
    private var surgeMode: SurgeMode?
    private var surgeTrafficActive = false
    private var surgeBusy = false
    private var state: NetworkState?
    private var draftServiceID: String?
    private var initial: Profile = [:]
    private var isAuto = false
    private var busy = false
    private var detection: Task<Void, Never>?
    private var lastReload: TimeInterval = 0
    private var dirty: Bool { values != initial }

    init(defaults: UserDefaults = .standard, read: @escaping () throws -> NetworkState = readNetwork,
         write: @escaping (Values, NetworkState) throws -> Void = applyNetwork,
         surge: SurgeClient = SurgeClient(), automaticAudio: AutomaticAudio? = nil) {
        self.defaults = defaults
        self.read = read
        self.write = write
        self.surge = surge
        self.automaticAudio = automaticAudio ?? AutomaticAudio(defaults: defaults)
        super.init()
        window.title = "网序"
        window.isReleasedWhenClosed = false
        build()
        self.automaticAudio.onUpdate = { [weak self] in self?.updateAudioControls() }
        updateAudioControls()
        initial = values
        refresh(keepEdits: false)
        reloadSurge()
        lastReload = ProcessInfo.processInfo.systemUptime
        window.contentView?.layoutSubtreeIfNeeded()
        let available = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? window.frame.height
        let chromeHeight = window.frame.height - window.contentLayoutRect.height
        window.setContentSize(NSSize(width: window.contentLayoutRect.width,
                                     height: min(document.frame.height, available - chromeHeight)))
        window.center()
    }

    private func heading(_ text: String, _ size: CGFloat) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: .semibold)
        return label
    }

    private func button(_ button: NSButton, _ title: String, _ action: Selector) {
        button.title = title
        button.bezelStyle = .rounded
        button.target = self
        button.action = action
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 9
        return row
    }

    private func column(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let column = NSStackView(views: views)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = spacing
        for view in views {
            view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        return column
    }

    private func card(_ views: [NSView]) -> NSBox {
        let box = NSBox()
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.cornerRadius = 12
        box.borderWidth = 1
        box.borderColor = .separatorColor
        box.fillColor = .controlBackgroundColor
        box.contentViewMargins = .zero
        let body = column(views, spacing: 10)
        body.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        box.contentView = content
        content.addSubview(body)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: box.topAnchor, constant: 16),
            body.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -16),
            body.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16),
            body.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -16),
        ])
        return box
    }

    private func symbol(_ name: String, color: NSColor) -> NSImageView {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        icon.contentTintColor = color
        icon.symbolConfiguration = .init(pointSize: 16, weight: .medium)
        icon.widthAnchor.constraint(equalToConstant: 21).isActive = true
        return icon
    }

    private func reveal(_ view: NSView, pulse: Bool = false) {
        guard window.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        view.wantsLayer = true
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.35
        fade.toValue = 1
        fade.duration = 0.19
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        view.layer?.add(fade, forKey: "stateFeedback")
        if pulse {
            let scale = CAKeyframeAnimation(keyPath: "transform.scale")
            scale.values = [1.0, 1.14, 1.0]
            scale.keyTimes = [0, 0.42, 1]
            scale.duration = 0.23
            scale.calculationMode = .cubic
            view.layer?.add(scale, forKey: "ruleFeedback")
        }
    }

    private func input(_ name: String, _ placeholder: String) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = placeholder
        field.setAccessibilityLabel(name)
        field.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        field.delegate = self
        return field
    }

    private func paired(_ left: NSView, _ right: NSView) -> NSStackView {
        let pair = row([left, right])
        pair.spacing = 24
        pair.distribution = .fillEqually
        return pair
    }

    private func separator() -> NSBox {
        let line = NSBox()
        line.boxType = .separator
        return line
    }

    private func showNetworkDetails(_ profile: Profile) {
        let servers = dnsServers(in: profile["dns"] ?? "")
        for (key, field) in networkValues {
            let value: String
            switch key {
            case "dns": value = servers.first ?? ""
            case "backup": value = servers.dropFirst().joined(separator: "\n")
            default: value = profile[key] ?? ""
            }
            field.stringValue = value.isEmpty ? (key == "backup" ? "—" : "未获取") : value
            field.textColor = value.isEmpty ? .secondaryLabelColor : .labelColor
            field.toolTip = value.isEmpty ? nil : value
        }
    }

    private func audioCard() -> NSView {
        func condition(_ title: String, _ image: String, _ toggle: NSSwitch, _ action: Selector) -> NSView {
            toggle.target = self
            toggle.action = action
            toggle.setAccessibilityLabel(title)
            toggle.controlSize = .small
            return row([symbol(image, color: .secondaryLabelColor), NSTextField(labelWithString: title), NSView(), toggle])
        }
        let lid = condition("合盖静音", "laptopcomputer", lidMute, #selector(changeLidMute))
        let battery = condition("电池供电时静音", "battery.75", batteryMute, #selector(changeBatteryMute))
        speakerIcon.symbolConfiguration = .init(pointSize: 18, weight: .medium)
        speakerIcon.widthAnchor.constraint(equalToConstant: 22).isActive = true
        let header = row([speakerIcon, heading("内置扬声器", 16), NSView()])
        audioStatus.font = .systemFont(ofSize: 12)
        return card([header, lid, battery, audioStatus])
    }

    private func networkCard() -> NSView {
        button(importValues, "填入当前网络值", #selector(fillCurrent))
        let titles = paired(row([symbol("wifi", color: .systemTeal), heading("当前 Wi-Fi", 16), NSView()]),
                            row([heading("固定配置", 16), NSView(), importValues]))
        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: 12)
        note.font = .systemFont(ofSize: 12)
        networkDetails.orientation = .vertical
        networkDetails.alignment = .leading
        networkDetails.spacing = 6
        for (key, name, placeholder) in [
            ("ip", "IPv4 地址", "192.168.1.20"),
            ("mask", "子网掩码", "255.255.255.0"),
            ("gateway", "默认网关", "192.168.1.1"),
            ("dns", "首选 DNS", "首选 DNS"),
            ("backup", "备用 DNS", "备用 DNS（可选）")
        ] {
            let label = NSTextField(labelWithString: name)
            label.textColor = .secondaryLabelColor
            label.widthAnchor.constraint(equalToConstant: 76).isActive = true
            let current = NSTextField(wrappingLabelWithString: "")
            current.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
            current.lineBreakMode = .byCharWrapping
            current.isSelectable = true
            current.setAccessibilityLabel("当前" + name)
            networkValues[key] = current
            let field: NSTextField
            if key == "backup" {
                field = secondaryDNS
                field.toolTip = "备用 DNS 可留空。多个地址用逗号分隔。"
            } else {
                field = input(name, placeholder)
                fields[key] = field
            }
            let line = paired(row([label, current]), field)
            networkDetails.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: networkDetails.widthAnchor).isActive = true
        }

        mode.target = self
        mode.action = #selector(toggle)
        mode.setAccessibilityLabel("自动获取地址、网关和 DNS")
        mode.controlSize = .small
        button(save, "只保存", #selector(saveClicked))
        button(apply, "保存并应用固定配置", #selector(applyClicked))
        apply.bezelColor = .controlAccentColor
        let actions = row([NSTextField(labelWithString: "自动获取"), mode, NSView(), save, apply])
        return card([titles, paired(status, note), separator(), networkDetails, separator(), actions])
    }

    private func surgeCard() -> NSView {
        surgePicker.target = self
        surgePicker.action = #selector(changeSurgeMode)
        surgePicker.setAccessibilityLabel("Surge 出站模式")
        surgePicker.selectedSegment = -1
        surgePicker.isEnabled = false
        surgeStatus.font = .systemFont(ofSize: 12)
        surgeStatus.textColor = .secondaryLabelColor
        for badge in surgeBadges {
            badge.onToggle = { [weak self] feature, enabled in self?.changeSurgeFeature(feature, enabled) }
        }
        let features = row(surgeBadges + [NSView()])
        return card([row([symbol("arrow.triangle.branch", color: .systemIndigo),
                          heading("Surge 出站模式", 16), NSView()]), surgePicker, features, surgeStatus])
    }

    private func detectionCard() -> NSView {
        button(detect, "开始检测", #selector(runDetection))
        let full = NSButton()
        button(full, "完整报告 ↗", #selector(openReport))
        result.font = .systemFont(ofSize: 12)
        result.textColor = .secondaryLabelColor
        result.isSelectable = true
        result.stringValue = "由 ipx.al 提供公网出口和 IP 健康分。"
        let title = heading("出口 IP 检测", 15)
        for control in [title, full, detect] as [NSControl] {
            control.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let strip = row([symbol("globe", color: .systemTeal), title, result, NSView(), full, detect])
        strip.setCustomSpacing(16, after: title)
        strip.setCustomSpacing(0, after: result)
        return card([strip])
    }

    private func buildTitlebar() {
        let refresh = NSButton()
        button(refresh, "刷新", #selector(refreshClicked))
        refresh.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        refresh.imagePosition = .imageLeading
        refresh.bezelStyle = .accessoryBarAction
        let appIcon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns").flatMap { NSImage(contentsOf: $0) }
        let icon = NSImageView(image: appIcon ?? NSImage(systemSymbolName: "wifi", accessibilityDescription: nil) ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 23).isActive = true
        icon.heightAnchor.constraint(equalTo: icon.widthAnchor).isActive = true
        window.titleVisibility = .hidden
        for (items, edge) in [([icon, heading("网序", 14)] as [NSView], NSLayoutConstraint.Attribute.left),
                              ([refresh], .right)] {
            let group = row(items)
            group.edgeInsets = NSEdgeInsets(top: 2, left: 5, bottom: 2, right: 10)
            group.setFrameSize(group.fittingSize)
            let accessory = NSTitlebarAccessoryViewController()
            accessory.layoutAttribute = edge
            accessory.view = group
            window.addTitlebarAccessoryViewController(accessory)
        }
    }

    private func build() {
        buildTitlebar()
        window.contentMinSize = NSSize(width: 720, height: 340)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        window.contentView = scroll
        scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false

        let surge = surgeCard()
        let audio = audioCard()
        let utilities = paired(surge, audio)
        utilities.spacing = 12
        utilities.alignment = .top
        surge.heightAnchor.constraint(equalTo: audio.heightAnchor).isActive = true
        let layout = column([networkCard(), utilities, detectionCard()], spacing: 12)
        layout.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(layout)
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            layout.topAnchor.constraint(equalTo: document.topAnchor, constant: 16),
            layout.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -16),
            layout.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 18),
            layout.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -18),
        ])
        window.initialFirstResponder = mode
    }

    private var values: Profile {
        var profile = fields.mapValues(\.stringValue)
        profile["dns"] = [profile["dns"] ?? "", secondaryDNS.stringValue]
            .filter { !$0.isEmpty }.joined(separator: ", ")
        return profile
    }

    private func display(_ profile: Profile) {
        for (key, value) in profile {
            if key == "dns" {
                let servers = dnsServers(in: value)
                fields[key]?.stringValue = servers.first ?? ""
                secondaryDNS.stringValue = servers.dropFirst().joined(separator: ", ")
            } else {
                fields[key]?.stringValue = value
            }
        }
    }

    private func dnsServers(in value: String) -> [String] {
        value.split { $0.isWhitespace || ",，;；".contains($0) }.map(String.init)
    }
    private func key(_ s: NetworkState) -> String { "fixedProfile." + s.id }
    private func saved(_ s: NetworkState) -> Profile? { defaults.dictionary(forKey: key(s)) as? Profile }

    private func message(_ text: String, error: Bool = false) {
        note.stringValue = text
        note.textColor = error ? .systemRed : .secondaryLabelColor
    }

    private func controls() {
        let enabled = state != nil && !busy
        for field in fields.values { field.isEnabled = enabled }
        secondaryDNS.isEnabled = enabled
        for button in [save, apply, importValues] { button.isEnabled = enabled }
        detect.isEnabled = !busy && detection == nil
        mode.isEnabled = enabled
        mode.state = isAuto ? .on : .off
    }

    @discardableResult
    func refresh(keepEdits: Bool = true) -> Bool {
        guard !busy else { return false }
        do {
            let next = try read()
            let previous = saved(next)
            let view = try next.inspect(saved: previous)
            let preserve = keepEdits && dirty && draftServiceID == next.id
            if !preserve, let draft = view["draft"] as? Profile {
                draftServiceID = next.id
                display(draft)
                initial = values
                message(previous == nil ? "已用当前网络值预填。请核对地址，再保存固定配置。" : "已载入上次保存的固定配置，可直接修改。")
            }
            if let state, !state.matches(next) || state.live != next.live { clearDetection() }
            state = next
            isAuto = view["auto"] as? Bool == true
            showNetworkDetails(view["current"] as? Profile ?? [:])
            status.stringValue = "服务  \(next.name)    ·    配置方式  \(view["mode"] as? String ?? "未知")"
            controls()
            return true
        } catch {
            // Keep the visible draft across a transient read failure. Disable all writes.
            showNetworkDetails([:])
            status.stringValue = "无法读取 Wi-Fi 设置"
            state = nil
            isAuto = false
            message(error.localizedDescription, error: true)
            controls()
            return false
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        message(dirty ? "有未保存的修改。" : "固定配置已载入。")
    }

    @objc func refreshClicked() {
        if refresh() { reveal(networkDetails) }
        reloadSurge()
        lastReload = ProcessInfo.processInfo.systemUptime
        automaticAudio.sync()
    }

    /// Re-reads Wi-Fi and Surge when the app comes back to the front, skipping
    /// bursts of activations so quick window switching does not spawn surge-cli each time.
    func reloadIfStale(after interval: TimeInterval = 2) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastReload >= interval else { return }
        lastReload = now
        refresh()
        reloadSurge()
    }

    private func updateAudioControls() {
        let lidEnabled = automaticAudio.isEnabled(.lid)
        let batteryEnabled = automaticAudio.isEnabled(.battery)
        let closed = automaticAudio.status(.lid)
        let onBattery = automaticAudio.status(.battery)
        lidMute.isEnabled = lidEnabled || closed != nil
        lidMute.state = lidEnabled ? .on : .off
        batteryMute.isEnabled = batteryEnabled || onBattery != nil
        batteryMute.state = batteryEnabled ? .on : .off
        let issue = automaticAudio.outputIssue
            ?? automaticAudio.listenerIssue(.lid)
            ?? automaticAudio.listenerIssue(.battery)
        let triggered = (lidEnabled && closed == true) || (batteryEnabled && onBattery == true)
        let text: String
        if let issue { text = issue }
        else if triggered { text = "已触发自动静音" }
        else if (lidEnabled && closed == nil) || (batteryEnabled && onBattery == nil) { text = "正在等待系统状态" }
        else if lidEnabled || batteryEnabled { text = "规则已开启，等待条件满足" }
        else { text = "自动静音已关闭" }
        let changed = audioStatus.stringValue != text
        audioStatus.stringValue = text
        audioStatus.textColor = issue == nil ? .secondaryLabelColor : .systemRed
        speakerIcon.image = NSImage(systemSymbolName: triggered ? "speaker.slash.fill" : "speaker.wave.2",
                                    accessibilityDescription: nil)
        speakerIcon.contentTintColor = lidEnabled || batteryEnabled ? .systemTeal : .secondaryLabelColor
        if changed { reveal(audioStatus) }
    }

    @objc private func changeLidMute() {
        automaticAudio.setEnabled(lidMute.state == .on, for: .lid)
        reveal(speakerIcon, pulse: true)
    }

    @objc private func changeBatteryMute() {
        automaticAudio.setEnabled(batteryMute.state == .on, for: .battery)
        reveal(speakerIcon, pulse: true)
    }

    @objc private func changeSurgeMode() {
        let choices = SurgeMode.allCases
        guard let current = surgeMode, choices.indices.contains(surgePicker.selectedSegment) else { return }
        let requested = choices[surgePicker.selectedSegment]
        guard requested != current else {
            if !surgeTrafficActive { surgePicker.selectedSegment = -1 }
            return
        }
        clearDetection()
        reloadSurge(.mode(requested))
    }

    private func changeSurgeFeature(_ feature: SurgeFeature, _ enabled: Bool) {
        clearDetection()
        reloadSurge(.feature(feature, enabled))
    }

    func reloadSurge(_ change: SurgeChange? = nil) {
        guard let pid = surge.runningPID() else {
            surgeMode = nil
            surgeTrafficActive = false
            surgePicker.selectedSegment = -1
            surgePicker.isEnabled = false
            surgeStatus.stringValue = SurgeClient.stoppedMessage
            surgeStatus.toolTip = nil
            for badge in surgeBadges {
                badge.isInteractive = false
                badge.update(nil)
            }
            return
        }
        guard !surgeBusy else { return }
        surgeBusy = true
        surgePicker.selectedSegment = -1
        surgePicker.isEnabled = false
        for badge in surgeBadges { badge.isInteractive = false }
        switch change {
        case nil: surgeStatus.stringValue = "正在读取 Surge 模式…"
        case .mode: surgeStatus.stringValue = "正在切换 Surge 模式…"
        case .feature(let feature, let enabled):
            surgeStatus.stringValue = "正在\(enabled ? "开启" : "关闭")「\(feature.title)」…"
        }
        let client = surge
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let update = Result {
                switch change {
                case .mode(let mode): try client.set(mode, for: pid)
                case .feature(let feature, let enabled): try client.setFeature(feature, enabled, for: pid)
                case nil: break
                }
            }
            let actual = Result { try client.read() }
            let features = (try? client.readFeatures()) ?? [:]
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                surgeBusy = false
                guard surge.runningPID() == pid else {
                    reloadSurge()
                    return
                }
                for badge in surgeBadges {
                    badge.isInteractive = features[badge.feature] != nil
                    badge.update(features[badge.feature])
                }
                surgeTrafficActive = features.values.contains(true)
                surgeStatus.toolTip = nil
                if case .failure(let error) = update { surgeStatus.toolTip = error.localizedDescription }
                surgeMode = try? actual.get()
                surgePicker.selectedSegment = surgeTrafficActive
                    ? surgeMode.flatMap { SurgeMode.allCases.firstIndex(of: $0) } ?? -1
                    : -1
                surgePicker.isEnabled = surgeMode != nil
                if case .feature(let feature, let enabled) = change, features[feature] != enabled {
                    var text = "未能\(enabled ? "开启" : "关闭")「\(feature.title)」。"
                    if case .failure(let error) = update { text += error.localizedDescription }
                    surgeStatus.stringValue = text
                } else if let mode = surgeMode {
                    if case .mode(let requested) = change, requested != mode {
                        surgeStatus.stringValue = "切换未生效。当前仍为「\(mode.title)」。"
                    } else if surgeTrafficActive {
                        surgeStatus.stringValue = "当前为「\(mode.title)」。\(mode.description)"
                    } else {
                        let takeover = features.count == SurgeFeature.allCases.count
                            ? "系统代理与增强模式均已关闭。"
                            : "接管状态未确认。"
                        surgeStatus.stringValue = "\(takeover)已配置「\(mode.title)」。"
                    }
                } else if case .failure(let error) = actual {
                    surgeStatus.stringValue = error.localizedDescription
                }
            }
        }
    }

    @objc private func fillCurrent() {
        guard refresh(), let state else { return }
        do {
            let view = try state.inspect(saved: nil)
            guard let current = view["current"] as? Profile,
                  current.values.contains(where: { !$0.isEmpty }) else {
                throw WiFiError("当前 Wi-Fi 没有可读取的网络值。")
            }
            display(current.filter { !$0.value.isEmpty })
            message("已填入可读取的当前网络值，可继续编辑。")
        } catch { message(error.localizedDescription, error: true) }
    }

    @objc private func saveClicked() {
        guard let state else { return }
        do {
            let plan = try core(["action":"fixed", "profile":values])
            guard let profile = plan["profile"] as? Profile else { throw WiFiError("配置格式无效。") }
            defaults.set(profile, forKey: key(state))
            display(profile)
            initial = values
            message("固定配置已保存。")
        } catch { message(error.localizedDescription, error: true) }
    }

    @objc private func applyClicked() { change(automatic: false, fixed: values) }

    @objc private func toggle() {
        mode.state = isAuto ? .on : .off
        change(automatic: !isAuto, fixed: isAuto ? values : nil)
    }

    private func change(automatic: Bool, fixed: Profile?) {
        guard let expected = state, !busy else { return }
        do {
            var request: Values = ["action": automatic ? "automatic" : "fixed"]
            request["profile"] = fixed
            let plan = try core(request)
            var remember = plan["profile"] as? Profile
            if automatic && saved(expected) == nil && expected.ipv4["ConfigMethod"] as? String == "Manual" {
                // Capture a complete existing manual configuration on the first switch to DHCP.
                let source = try expected.inspect(saved: nil)["current"] as? Profile
                if let source { remember = (try? core(["action":"fixed", "profile":source]))?["profile"] as? Profile }
            }
            busy = true
            controls()
            message("正在应用到 \(expected.name)…")
            clearDetection()
            let profileToRemember = remember
            let writer = write
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = Result { try writer(plan, expected) }
                DispatchQueue.main.async { [self] in
                    busy = false
                    switch outcome {
                    case .success:
                        if let profileToRemember { defaults.set(profileToRemember, forKey: key(expected)) }
                        if refresh(keepEdits: automatic) {
                            message(automatic ? "已切换为自动获取。" : "固定配置已保存并应用。")
                        }
                    case .failure(let error):
                        refresh()
                        message(error.localizedDescription, error: true)
                    }
                }
            }
        } catch { message(error.localizedDescription, error: true) }
    }

    private func clearDetection() {
        detection?.cancel()
        detection = nil
        detect.isEnabled = !busy
        result.stringValue = "由 ipx.al 提供公网出口和 IP 健康分。"
    }

    @objc private func runDetection() {
        detect.isEnabled = false
        result.stringValue = "正在查询 ipx.al…"
        detection = Task {
            do {
                let text = try await detectExit()
                guard !Task.isCancelled else { return }
                result.stringValue = text
            } catch {
                guard !Task.isCancelled else { return }
                result.stringValue = "检测失败，可重试或打开完整报告。\(error.localizedDescription)"
            }
            reveal(result)
            detect.isEnabled = true
            detection = nil
        }
    }

    @objc private func openReport() {
        if !NSWorkspace.shared.open(URL(string: "https://ipx.al/")!) {
            result.stringValue = "无法打开默认浏览器，请访问 https://ipx.al/。"
        }
    }

    func mayClose() -> Bool {
        if busy { message("请等待本次网络设置完成。"); return false }
        if dirty {
            let alert = NSAlert()
            alert.messageText = "放弃未保存的固定配置修改？"
            alert.addButton(withTitle: "继续编辑")
            alert.addButton(withTitle: "放弃修改")
            return alert.runModal() == .alertSecondButtonReturn
        }
        return true
    }
}
