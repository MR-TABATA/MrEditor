import AppKit

/// 書式の操作を並べた、開いたままにできる小さな窓。押すと前面の文書の選択範囲に効く。
/// 本文の選択を奪わないように、ボタンを押してもキーウィンドウにならない。
final class ToolboxWindowController: NSWindowController {

    struct Item {
        let title: String
        let run: () -> Void
    }

    struct Section {
        let title: String
        let items: [Item]
    }

    private var actions: [() -> Void] = []
    private var placed = false
    private static let frameName = "MrEditorToolbox"

    init(sections: [Section]) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 100),
                            styleMask: [.titled, .closable, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.title = L("toolbox.title")
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        build(sections)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    /// 初回は、前に置いた位置があればそこへ。無ければ本文の窓の右上に出す。
    func show(beside main: NSWindow?) {
        guard let window else { return }
        if !placed {
            placed = true
            if !window.setFrameUsingName(Self.frameName), let main {
                let screen = (main.screen ?? NSScreen.main)?.visibleFrame ?? main.frame
                let x = min(main.frame.maxX + 8, screen.maxX - window.frame.width)
                let y = max(main.frame.maxY - window.frame.height, screen.minY)
                window.setFrameOrigin(NSPoint(x: x, y: y))
            }
            window.setFrameAutosaveName(Self.frameName)
        }
        window.orderFront(nil)
    }

    private func build(_ sections: [Section]) {
        guard let content = window?.contentView else { return }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false

        let hint = NSTextField(labelWithString: L("toolbox.hint"))
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        stack.addArrangedSubview(hint)

        for section in sections {
            if let last = stack.arrangedSubviews.last { stack.setCustomSpacing(7, after: last) }
            let header = NSTextField(labelWithString: section.title)
            header.font = .boldSystemFont(ofSize: 11)
            stack.addArrangedSubview(header)
            // 2 列に並べる。
            for start in stride(from: 0, to: section.items.count, by: 2) {
                let pair = section.items[start..<min(start + 2, section.items.count)]
                let row = NSStackView(views: pair.map(makeButton))
                row.orientation = .horizontal
                row.spacing = 6
                stack.addArrangedSubview(row)
            }
        }

        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
        ])
        content.layoutSubtreeIfNeeded()
        window?.setContentSize(content.fittingSize)
    }

    private func makeButton(_ item: Item) -> NSButton {
        let button = NSButton(title: item.title, target: self, action: #selector(pressed(_:)))
        button.bezelStyle = .regularSquare   // 高さを指定できる形
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        button.tag = actions.count
        button.widthAnchor.constraint(equalToConstant: 172).isActive = true
        button.heightAnchor.constraint(equalToConstant: 25).isActive = true
        actions.append(item.run)
        return button
    }

    @objc private func pressed(_ sender: NSButton) {
        guard actions.indices.contains(sender.tag) else { return }
        actions[sender.tag]()
    }
}
