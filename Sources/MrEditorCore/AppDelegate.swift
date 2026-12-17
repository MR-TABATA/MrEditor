import AppKit

/// **`NSMenuItemValidation` への適合は必須。** これが無いと `validateMenuItem` は
/// Objective-C から見えず、AppKit は一度も呼ばない ——「メソッドは書いてあるのに、
/// チェックマークも無効化も一切効かない」という、黙って壊れる形になる（2026-08-19 に
/// この状態で出荷されていたのを発見）。Swift 4 以降、NSObject を継承していても
/// メンバーは自動では @objc にならないため、適合だけが唯一の入口。
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    private var windowController: MainWindowController?
    private var followItem: NSMenuItem?
    private var recentMenu: NSMenu?
    /// クリップボード履歴の表示先は編集メニューとツールバーの2つある。両方とも
    /// `menuNeedsUpdate` を同じ delegate（self）で受けるので、ここで見分ける。
    private var clipboardHistoryMenus: [NSMenu] = []
    /// 簡易クリップボード履歴（B6・無料コア）。永続化しない。メモリ `clipboard-history-corporate-angle`。
    private let clipboardHistory = ClipboardHistory()
    /// 開いた遠隔の面。持っておかないと即座に閉じる（NSWindowController は自分を保持しない）。
    private var remoteWindows: [RemoteWindowController] = []
    private var folderWindows: [FolderWindowController] = []
    private var preferencesController: PreferencesWindowController?
    private var pathOpenController: PathOpenWindowController?
    /// 流し込み中の一時ファイル → 入力が終わったときの後始末。
    private var pipeEnders: [String: () -> Void] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 配布アプリ固有のアイコンを優先し、バンドル無しの開発起動ではコアのアイコンを使う。
        let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
            ?? Bundle.module.url(forResource: "AppIcon", withExtension: "icns")
        if let url = iconURL,
           let icon = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = icon
        }
        buildMenu()

        // Finder からの起動では open(_:) がここより先に届きうる。作り直すと
        // そのとき開いたドキュメントを取りこぼすため、既にあれば使い回す。
        let controller = ensureController()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // カラーパネルを復元させない。
        //
        // NSColorPanel は macOS のウィンドウ復元の対象なので、環境設定で一度色を選ぶと、
        // **以後アプリを起動するたびに勝手に開く**。起動直後に色を選びたい人はいない。
        let colorPanel = NSColorPanel.shared
        colorPanel.isRestorable = false
        DispatchQueue.main.async { if colorPanel.isVisible { colorPanel.close() } }

        // コマンドライン引数で渡されたパスを全て開く。
        for url in Intake.fileArguments() { controller.open(url: url) }

        // `mreditor --wait` の依頼。置き場を**起動時にも**走査する（アプリが起動していなかったとき、
        // 通知は起動途中で取りこぼされるため）。起動後は、通知を受けるたびに走査する。
        controller.processWaitRequests()
        DistributedNotificationCenter.default().addObserver(
            forName: EditorWait.notificationName, object: nil, queue: .main
        ) { [weak self] _ in
            self?.ensureController().processWaitRequests()
        }

        // 2 回目以降の `| mreditor` が、書き足している一時ファイルのパスを渡してくる（B15）。
        // 最初のデータで開き（末尾を追う）、入力が終わったら追従をやめる。
        let center = DistributedNotificationCenter.default()
        center.addObserver(forName: Intake.pipeNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let path = note.userInfo?["path"] as? String else { return }
            let url = URL(fileURLWithPath: path)
            guard Intake.isScratchFile(url) else { return }
            let c = self.ensureController()
            c.showWindow(nil)
            self.pipeEnders[path] = c.openPipedStream(url)
            NSApp.activate(ignoringOtherApps: true)
        }
        center.addObserver(forName: Intake.pipeEndNotification, object: nil, queue: .main) { [weak self] note in
            guard let path = note.userInfo?["path"] as? String else { return }
            self?.pipeEnders.removeValue(forKey: path)?()
        }

        // パイプで渡された中身を受け取る（`kubectl logs … | mreditor`）。
        //
        // Finder や Dock から起動したときも端末ではないので、`isatty` だけでは
        // 判定にならない。FIFO か通常ファイルのときだけ受ける（Intake.stdinIsPiped）。
        //
        // 読み切るまで待つが、UI を止めない。10 GB のログを流し込まれても操作は
        // 生きたままで、読み終えた時点でタブが増える。
        // 読み切るのを待たずに、最初のデータが届いた時点で開いて末尾を追う
        // （`tail -f app.log | mreditor`）。UI は止めない。
        if Intake.stdinIsPiped() {
            DispatchQueue.global(qos: .userInitiated).async {
                var ender: (() -> Void)?
                Intake.streamStdin(onFirstData: { url in
                    DispatchQueue.main.async { ender = controller.openPipedStream(url) }
                }, onEnd: { _ in
                    DispatchQueue.main.async { ender?() }
                })
            }
        }

        // 前回終了時のファイル一覧を復元する。**ファイルを開いて起動したときも必ず呼ぶ**：
        // 復元を飛ばすと、起動時のオープンが前回のセッション（未保存の新規の本文を含む）を
        // 書き潰してしまう。開いたファイルを優先する判断は restoreSession 側が持つ。
        // ウィンドウが表示され切ってから復元する（同期実行だと復元直後のペインが
        // 初回描画されず、操作するまで本文が空に見える問題を避ける）。
        DispatchQueue.main.async { controller.restoreSession() }

        // 自動更新（Sparkle）。App Store 配布ではないので、新版は自分で確かめる。
        // feed を宣言していない .app（開発ビルドなど）では何も起きない。
        MainActor.assumeIsolated { AppUpdater.shared.start() }

        // クリップボード履歴のポーリングを開始（常駐中は他アプリのコピーも拾う）。
        // 記録された瞬間に全メニューを更新し直す ── ツールバーの NSMenuToolbarItem は
        // 開くたびの menuNeedsUpdate が呼ばれない（編集メニューのサブメニューは呼ばれる）
        // ことが実機で分かったため、delegate の遅延更新だけに頼らない。
        clipboardHistory.onChange = { [weak self] in self?.refreshClipboardHistoryMenus() }
        clipboardHistory.start()

    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    /// 他のアプリへ切り替えた時点で未保存の本文をディスクへ書き出す。
    /// 打鍵のデバウンス待ちのまま落ちても（クラッシュ・強制終了）失わないため。
    func applicationDidResignActive(_ notification: Notification) {
        windowController?.flushDrafts()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let c = windowController else { return .terminateNow }
        return Self.terminateReply(confirm: c.confirmTerminate, releaseWaiters: c.releaseAllWaiters)
    }

    /// 終了してよいかの確認と、待ち手の解放をつなぐ（画面から切り離してあるので、試験で確かめられる）。
    ///
    /// `mreditor --wait` で待っている呼び出し元（git など）は、**終了すると決まったときだけ**、終了コード 0 で戻す。
    /// 解放しないと、⌘Q で「書き終わった」つもりなのに、待ち手が「アプリが消えた」として 1 を返し、
    /// git がコミットを中止する。確認で「キャンセル」されたとき（終了しない）は、解放しない。
    static func terminateReply(confirm: () -> Bool, releaseWaiters: () -> Void) -> NSApplication.TerminateReply {
        guard confirm() else { return .terminateCancel }
        releaseWaiters()
        return .terminateNow
    }

    // Finder からの「で開く」/ ファイルドロップ（複数可）＋ 共有リンク（mreditor://）。
    func application(_ application: NSApplication, open urls: [URL]) {
        let c = ensureController()
        c.showWindow(nil)
        for url in urls {
            if SettingsBundle.isSettingsURL(url) {
                // 外観の共有リンク：確認のうえ適用（見た目が黙って変わらないように）。
                SettingsShare.apply(url: url, presenting: NSApp.keyWindow ?? c.window)
            } else {
                c.open(url: url)
            }
        }
    }

    private func ensureController() -> MainWindowController {
        if let c = windowController { return c }
        let c = MainWindowController()
        windowController = c
        return c
    }

    @objc private func showAbout(_ sender: Any?) {
        // バンドル未使用（開発ビルド）でも名前・バージョンが正しく出るよう明示指定する。
        // `.version`（括弧内のビルド番号）は空にして重複表示を抑える。
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: AppInfo.name,
            .applicationVersion: AppInfo.version,
            .version: "",
            .credits: aboutCredits(),
        ])
        NSApp.activate(ignoringOtherApps: true)
    }

    /// About パネル下部の説明文。タグライン（本文色）＋著作権表示（副次色・小さめ）を
    /// 中央寄せで積む。文言はローカライズ（ja/en）から引く。
    private func aboutCredits() -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 2

        let credits = NSMutableAttributedString(
            string: L("about.credits"),
            attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
            ])
        credits.append(NSAttributedString(
            string: "\n\n" + L("about.copyright"),
            attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph,
            ]))
        return credits
    }

    @objc private func checkForUpdates(_ sender: Any?) {
        MainActor.assumeIsolated { AppUpdater.shared.checkForUpdates() }   // 結果は Sparkle が画面に出す
    }

    @objc private func newDocument(_ sender: Any?) {
        ensureController().newDocument()
    }

    @objc private func openDocument(_ sender: Any?) {
        ensureController().openDocument(sender)
    }

    @objc private func openMergedByTime(_ sender: Any?) {
        ensureController().openMergedByTime(sender)
    }

    @objc private func performFind(_ sender: Any?) {
        windowController?.showSearch()
    }

    @objc private func performFindNext(_ sender: Any?) { windowController?.findNext() }
    @objc private func performFindPrev(_ sender: Any?) { windowController?.findPrev() }

    // 一致行の前後に出す行数（grep -C）。1 行ずつ伸ばして「もう 1 行前が見たい」に応える。
    @objc private func performToggleBookmark(_ sender: Any?) {
        windowController?.toggleBookmark()
    }

    @objc private func performNextBookmark(_ sender: Any?) {
        windowController?.goToBookmark(forward: true)
    }

    @objc private func performPrevBookmark(_ sender: Any?) {
        windowController?.goToBookmark(forward: false)
    }

    @objc private func performToggleInspector(_ sender: Any?) {
        windowController?.toggleInspector(sender)
    }

    @objc private func increaseFilterContext(_ sender: Any?) {
        guard let c = windowController else { return }
        c.setFilterContextLines(c.filterContextLines + 1)
    }
    @objc private func decreaseFilterContext(_ sender: Any?) {
        guard let c = windowController else { return }
        c.setFilterContextLines(c.filterContextLines - 1)
    }

    @objc private func performCloseDocument(_ sender: Any?) {
        if let c = windowController { c.closeActiveDocument() } else { NSApp.keyWindow?.performClose(nil) }
    }

    /// いま前面にある遠隔の窓（あれば）。⌘S はそちらを優先する。
    private var keyRemoteWindow: RemoteWindowController? {
        remoteWindows.first { $0.window === NSApp.keyWindow }
    }

    @objc private func performSave(_ sender: Any?) {
        if let remote = keyRemoteWindow { return remote.saveEdits() }
        windowController?.saveActiveDocument()
    }
    @objc private func performSaveAs(_ sender: Any?) { windowController?.saveActiveDocumentAs() }
    @objc private func performRevert(_ sender: Any?) { windowController?.revertActiveDocument() }
    @objc private func performPrint(_ sender: Any?) { windowController?.printActiveDocument() }

    @objc private func reopenWithEncoding(_ sender: NSMenuItem) {
        let list = DetectedEncoding.selectable
        guard sender.tag >= 0, sender.tag < list.count else { return }
        windowController?.reopenActiveDocument(withEncoding: list[sender.tag])
    }

    @objc private func setSaveEncoding(_ sender: NSMenuItem) {
        let list = DetectedEncoding.selectable
        guard sender.tag >= 0, sender.tag < list.count else { return }
        windowController?.setActiveSaveEncoding(to: list[sender.tag])
    }

    @objc private func performGoToLine(_ sender: Any?) { windowController?.promptGoToLine() }

    @objc private func performZoomIn(_ sender: Any?) { windowController?.zoomIn() }
    @objc private func performZoomOut(_ sender: Any?) { windowController?.zoomOut() }
    @objc private func performZoomReset(_ sender: Any?) { windowController?.zoomReset() }

    // 比較（diff）。4 つの入口とも windowController が同じ DiffViewer へ流す。
    @objc private func compareFiles(_ sender: Any?)         { windowController?.compareFiles() }
    @objc private func compareOpenDocuments(_ sender: Any?) { windowController?.compareOpenDocuments() }
    @objc private func compareWithClipboard(_ sender: Any?) { windowController?.compareWithClipboard() }
    @objc private func compareWithURL(_ sender: Any?)       { windowController?.compareWithURL() }
    @objc private func nextDifference(_ sender: Any?)       { windowController?.activeDiffViewer?.nextHunk() }
    /// 入口ではなく**比べ方**の切り替え（値を無視して形だけ見る）。どの入口から来ても効く。
    @objc private func toggleFormatCompare(_ sender: Any?)  { windowController?.activeDiffViewer?.toggleFormatCompare() }
    @objc private func adoptHunk(_ sender: Any?)            { windowController?.activeDiffViewer?.adoptCurrentHunk() }
    @objc private func revertHunk(_ sender: Any?)           { windowController?.activeDiffViewer?.revertCurrentHunk() }
    @objc private func saveMergedResult(_ sender: Any?)     { windowController?.activeDiffViewer?.saveMerged() }
    @objc private func previousDifference(_ sender: Any?)   { windowController?.activeDiffViewer?.previousHunk() }

    @objc private func setStructuredMode(_ sender: NSMenuItem) {
        let modes = StructuredMode.allCases
        let mode: StructuredMode? = (sender.tag >= 0 && sender.tag < modes.count) ? modes[sender.tag] : nil
        windowController?.setActiveStructuredMode(mode)
    }

    @objc private func toggleJsonQuery(_ sender: NSMenuItem) {
        windowController?.toggleActiveJsonQuery()
    }

    @objc private func toggleColumnRuler(_ sender: NSMenuItem) {
        windowController?.toggleActiveColumnRuler()
    }

    @objc private func resetOverlayPositions(_ sender: NSMenuItem) {
        windowController?.resetOverlayPositions()
    }

    @objc private func alignToColumnGuides(_ sender: NSMenuItem) {
        windowController?.alignActiveToColumnGuides()
    }

    @objc private func editColumnFields(_ sender: NSMenuItem) {
        windowController?.editActiveColumnFields()
    }

    @objc private func clearColumnGuides(_ sender: NSMenuItem) {
        windowController?.clearActiveColumnGuides()
    }

    @objc private func applyTextTransform(_ sender: NSMenuItem) {
        guard let t = TextTransform(rawValue: sender.tag) else { return }
        windowController?.applyActiveTextTransform(t)
    }

    private var toolbox: ToolboxWindowController?

    @objc private func openToolbox(_ sender: Any?) {
        if toolbox == nil { toolbox = ToolboxWindowController(sections: toolboxSections()) }
        // 開いていれば閉じる（同じキーで出し入れする）。
        if toolbox?.window?.isVisible == true { toolbox?.close() }
        else { toolbox?.show(beside: windowController?.window) }
    }

    private func toolboxSections() -> [ToolboxWindowController.Section] {
        func items(_ transforms: [TextTransform]) -> [ToolboxWindowController.Item] {
            transforms.map { t in
                .init(title: L(t.localizationKey)) { [weak self] in
                    self?.windowController?.applyActiveTextTransform(t)
                }
            }
        }
        let extras: [ToolboxWindowController.Item] = [
            .init(title: L("menu.format.numberLines")) { [weak self] in
                self?.windowController?.numberActiveSelectionLines()
            },
            .init(title: L("menu.format.splitLines")) { [weak self] in
                self?.windowController?.splitActiveSelectionIntoLines()
            },
            .init(title: L("menu.alignToColumnGuides")) { [weak self] in
                self?.windowController?.alignActiveToColumnGuides()
            },
            .init(title: L("menu.format.filter")) { [weak self] in
                self?.windowController?.filterActiveSelectionThroughCommand()
            },
        ]
        return [
            .init(title: L("toolbox.lines"), items: items(TextTransform.lineGroup) + extras),
            .init(title: L("toolbox.case"), items: items(TextTransform.caseGroup)),
            .init(title: L("toolbox.encoding"), items: items(TextTransform.encodingGroup)),
            .init(title: L("toolbox.dateTime"), items: items(TextTransform.dateTimeGroup)),
            .init(title: L("toolbox.japanese"), items: items(TextTransform.dakutenGroup)),
        ]
    }

    @objc private func filterThroughCommand(_ sender: Any?) {
        windowController?.filterActiveSelectionThroughCommand()
    }

    @objc private func splitLines(_ sender: Any?) {
        windowController?.splitActiveSelectionIntoLines()
    }

    @objc private func numberLines(_ sender: Any?) {
        windowController?.numberActiveSelectionLines()
    }

    // マルチカーソル（キャレットを上下に足す／同じ語を次々に選ぶ）。
    @objc private func addCaretAbove(_ sender: Any?) { windowController?.addCaretToActive(above: true) }
    @objc private func addCaretBelow(_ sender: Any?) { windowController?.addCaretToActive(above: false) }
    @objc private func selectNextOccurrence(_ sender: Any?) { windowController?.selectNextOccurrenceInActive() }

    // MARK: - 最近使った項目

    @objc private func openRecent(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        ensureController().open(url: url)
    }

    @objc private func clearRecent(_ sender: Any?) {
        NSDocumentController.shared.clearRecentDocuments(sender)
    }

    @objc private func performReopenClosedDocument(_ sender: Any?) {
        windowController?.reopenLastClosedDocument()
    }

    /// 遠隔の面を開く（`⌃⌘O`）。
    ///
    /// **手元のビューアとは別の面。** 手元は行インデックスの上に建っていて、
    /// それを遠隔で作ると全体を引いてしまう（「落とさない」が意味を失う）。
    /// 遠隔で見たいのは末尾と絞り込みの結果だけなので、索引の要らない面を別に持つ。
    @objc func openRemote(_ sender: Any?) {
        let controller = RemoteWindowController()
        remoteWindows.append(controller)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// 手元のフォルダを選んで、ツリーの窓を開く（⌥⇧⌘O）。
    @objc private func openFolder(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        showFolder(url)
    }

    /// フォルダの窓を出す。同じフォルダの窓があれば、新しく作らず前面へ。
    private func showFolder(_ url: URL) {
        if let existing = folderWindows.first(where: { $0.folderURL.standardizedFileURL == url.standardizedFileURL }) {
            return existing.show()
        }
        let controller = FolderWindowController(
            folderURL: url,
            openHandler: { [weak self] file in self?.ensureController().open(url: file) },
            onClose: { [weak self] closed in self?.folderWindows.removeAll { $0 === closed } }
        )
        folderWindows.append(controller)
        controller.show()
    }

    /// リモートの接続履歴を消す。開いている遠隔の窓の候補も作り直す。
    @objc private func clearRemoteHistory(_ sender: Any?) {
        RemoteHistory.clear()
        remoteWindows.forEach { $0.reloadHistory() }
    }

    /// ターミナルや AI の回答からコピーしたパスを貼り付けて開く（⌥⌘O）。
    @objc private func openByPath(_ sender: Any?) {
        if pathOpenController == nil {
            pathOpenController = PathOpenWindowController(
                openHandler: { [weak self] url in self?.ensureController().open(url: url) },
                folderHandler: { [weak self] url in self?.showFolder(url) }
            )
        }
        pathOpenController?.show()
    }

    /// File ＞ 最近使った項目／Edit ＞ クリップボード履歴、サブメニューを開くたびに再構築する。
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === recentMenu { updateRecentMenu(menu); return }
        if clipboardHistoryMenus.contains(where: { $0 === menu }) { updateClipboardHistoryMenu(menu); return }
    }

    private func updateRecentMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let urls = NSDocumentController.shared.recentDocumentURLs
        if urls.isEmpty {
            let empty = NSMenuItem(title: L("menu.recentEmpty"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        for url in urls {
            let item = NSMenuItem(title: url.lastPathComponent,
                                  action: #selector(openRecent(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
            item.toolTip = url.path
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let clear = NSMenuItem(title: L("menu.clearRecent"),
                               action: #selector(clearRecent(_:)), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)
    }

    // MARK: - クリップボード履歴（簡易・B6）

    /// コピーが記録される・消去されるたびに呼ばれる（`ClipboardHistory.onChange`）。
    /// 開いているメニューが無くても軽い（数個の `NSMenuItem` を作り直すだけ）。
    private func refreshClipboardHistoryMenus() {
        for menu in clipboardHistoryMenus { updateClipboardHistoryMenu(menu) }
    }

    /// 呼ぶたびに新しいメニューを作り、`menuNeedsUpdate` で拾えるよう憶えておく。
    /// 編集メニューのサブメニューと、ツールバー項目（既定オフ）の両方がここを通る。
    ///
    /// **作った時点で中身を入れておく。** ツールバーの `NSMenuToolbarItem` は、空のまま
    /// 渡すと「開いても何も出ない」（`menuNeedsUpdate` を待たずに素通りする）ため、
    /// 遅延更新だけに任せず最初の1回はここで埋める。
    func makeClipboardHistoryMenu() -> NSMenu {
        let menu = NSMenu(title: L("menu.clipboardHistory"))
        menu.delegate = self
        clipboardHistoryMenus.append(menu)
        updateClipboardHistoryMenu(menu)
        return menu
    }

    /// ツールバーはこちらを使う。**delegate 更新にも onChange 通知にも頼らず、
    /// 押されたその場で作って即渡す。** `NSMenuToolbarItem` に `.menu` を持たせ続ける形では
    /// 実機で「押しても古い中身のまま」が何度直しても再現し、`.menu` 側のどこで
    /// キャッシュされているのか特定できなかったため、そもそも持たせない設計に変えた。
    func freshClipboardHistoryMenu() -> NSMenu {
        let menu = NSMenu(title: L("menu.clipboardHistory"))
        updateClipboardHistoryMenu(menu)   // 内部で tick() も呼ぶので最新の状態になる
        return menu
    }

    private func updateClipboardHistoryMenu(_ menu: NSMenu) {
        // ポーリングは 0.5 秒間隔。コピー直後にすぐ開かれると次の tick 前で古いままになるため、
        // 開く瞬間に強制的に 1 回読み直す（タイマー任せにしない）。
        clipboardHistory.tick()
        menu.removeAllItems()
        let entries = clipboardHistory.entries
        if entries.isEmpty {
            let empty = NSMenuItem(title: L("menu.clipboardHistoryEmpty"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        for entry in entries {
            let item = NSMenuItem(title: Self.clipboardMenuTitle(for: entry.text),
                                  action: #selector(selectClipboardHistoryItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = entry.text
            item.toolTip = entry.text
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let clear = NSMenuItem(title: L("menu.clearClipboardHistory"),
                               action: #selector(clearClipboardHistory(_:)), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)
    }

    /// 改行を含む・長い中身を、メニュー1行に収まる見出しにする。中身自体は `toolTip` で見せる。
    static func clipboardMenuTitle(for text: String, maxLength: Int = 60) -> String {
        let oneLine = text.replacingOccurrences(of: "\n", with: "⏎ ")
        guard oneLine.count > maxLength else { return oneLine }
        return String(oneLine.prefix(maxLength)) + "…"
    }

    /// 選んだ項目を、いま編集中の場所へ貼り付ける（一般 pasteboard 経由）。
    @objc private func selectClipboardHistoryItem(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: sender)
    }

    @objc private func clearClipboardHistory(_ sender: Any?) {
        clipboardHistory.clear()
    }

    @objc private func performFollow(_ sender: Any?) {
        let on = windowController?.toggleFollow() ?? false
        followItem?.state = on ? .on : .off
    }

    // MARK: - メニュー有効/無効

    /// アクティブなドキュメントの能力に応じてメニュー項目を有効/無効にする。
    /// （target nil の編集系＝Undo/Cut 等は NSTextView が自動で検証する。）
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(performSave(_:)), let remote = keyRemoteWindow {
            return remote.canSaveEdits
        }
        guard let c = windowController else { return true }
        switch item.action {
        case #selector(performSave(_:)), #selector(performSaveAs(_:)):
            return c.canSave
        case #selector(performRevert(_:)):
            return c.canRevert
        case #selector(performPrint(_:)):
            return c.canPrint   // 巨大ファイルは印刷不可（数百万ページになる）
        case #selector(reopenWithEncoding(_:)):
            let list = DetectedEncoding.selectable
            if item.tag >= 0, item.tag < list.count {
                item.state = (c.activeEncoding == list[item.tag]) ? .on : .off
            }
            return c.canReopenWithEncoding
        case #selector(setSaveEncoding(_:)):
            // 現在の保存エンコードにチェックを付ける（選び直しは自由なので有効のまま）。
            let list = DetectedEncoding.selectable
            if item.tag >= 0, item.tag < list.count {
                item.state = (c.activeSaveEncoding == list[item.tag]) ? .on : .off
            }
            return c.canSave
        case #selector(performFind(_:)), #selector(performFindNext(_:)), #selector(performFindPrev(_:)):
            return c.canSearch
        case #selector(performToggleBookmark(_:)):
            return c.hasDocument
        case #selector(performToggleInspector(_:)):
            item.title = c.isInspectorVisible ? L("menu.toggleInspector.hide") : L("menu.toggleInspector")
            return true
        // 飛び先が無いときは押せない ── 押しても何も起きないメニューは、
        // 「しおりが無い」のか「壊れている」のかが分からない。
        case #selector(performNextBookmark(_:)), #selector(performPrevBookmark(_:)):
            return c.hasBookmarks
        case #selector(increaseFilterContext(_:)):
            return c.canFilter && c.filterContextLines < FilterContext.maxContext
        case #selector(decreaseFilterContext(_:)):
            return c.canFilter && c.filterContextLines > 0
        case #selector(performFollow(_:)):
            item.state = c.isFollowingActive ? .on : .off
            return c.canFollow
        case #selector(performGoToLine(_:)), #selector(performCloseDocument(_:)):
            return c.hasActiveDocument
        case #selector(performReopenClosedDocument(_:)):
            return c.canReopenClosedDocument
        case #selector(nextDifference(_:)), #selector(previousDifference(_:)):
            return c.activeDiffViewer != nil
        case #selector(toggleFormatCompare(_:)):
            item.state = (c.activeDiffViewer?.isFormatCompare ?? false) ? .on : .off
            return c.activeDiffViewer != nil
        case #selector(adoptHunk(_:)), #selector(revertHunk(_:)):
            // 形で比べている間はマージを封じる（形が同じ＝中身は違う。採ると中身が消える）。
            guard let d = c.activeDiffViewer else { return false }
            return d.canMerge && d.hasCurrentHunk
        case #selector(saveMergedResult(_:)):
            return c.activeDiffViewer?.canMerge ?? false
        case #selector(setStructuredMode(_:)):
            let modes = StructuredMode.allCases
            let current = c.activeStructuredMode
            if item.tag < 0 { item.state = (current == nil) ? .on : .off }
            else if item.tag < modes.count { item.state = (current == modes[item.tag]) ? .on : .off }
            // JSON 整形は全文を保持する小ファイルペインのみ（大ファイルは項目を無効化）。
            if item.tag >= 0, item.tag < modes.count, modes[item.tag] == .json { return c.canStructuredJson }
            return c.canStructured
        case #selector(toggleJsonQuery(_:)):
            item.state = c.jsonQueryIsActive ? .on : .off
            return c.canJsonQuery
        case #selector(toggleColumnRuler(_:)):
            item.state = c.columnRulerIsVisible ? .on : .off
            return c.canColumnRuler
        case #selector(resetOverlayPositions(_:)):
            return c.hasMovedOverlays
        case #selector(alignToColumnGuides(_:)):
            return c.canAlignToColumnGuides
        case #selector(editColumnFields(_:)):
            return c.canColumnRuler
        case #selector(clearColumnGuides(_:)):
            return c.hasColumnGuides
        case #selector(applyTextTransform(_:)), #selector(filterThroughCommand(_:)),
             #selector(splitLines(_:)), #selector(numberLines(_:)):
            return c.canTransformText   // 編集可能なペインでのみ有効
        case #selector(addCaretAbove(_:)), #selector(addCaretBelow(_:)), #selector(selectNextOccurrence(_:)):
            return c.canMultiCursor     // マルチカーソルは小ファイルの編集ペインのみ

        default:
            return true
        }
    }

    // MARK: - メニュー

    private func buildMenu() {
        let mainMenu = NSMenu()

        // アプリメニュー
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu
        let appName = AppInfo.name
        let aboutItem = NSMenuItem(title: L("menu.about", appName),
                                   action: #selector(showAbout(_:)), keyEquivalent: "")
        aboutItem.target = self
        appMenu.addItem(aboutItem)
        // 更新確認は、バンドルが配布の出どころを宣言している .app だけに出す
        // （宣言の無い版で出すと、別製品のダウンロードを勧めることになる）。
        if AppUpdater.isAvailable {
            let updateItem = NSMenuItem(title: L("menu.checkForUpdates"),
                                        action: #selector(checkForUpdates(_:)), keyEquivalent: "")
            updateItem.target = self
            appMenu.addItem(updateItem)
        }
        appMenu.addItem(.separator())
        let prefsItem = NSMenuItem(title: L("menu.preferences"),
                                   action: #selector(openPreferences(_:)), keyEquivalent: ",")
        prefsItem.target = self
        appMenu.addItem(prefsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("menu.hide", appName),
                        action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("menu.quit", appName),
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        // ファイルメニュー
        let fileMenuItem = NSMenuItem()
        mainMenu.addItem(fileMenuItem)
        let fileMenu = NSMenu(title: L("menu.file"))
        fileMenuItem.submenu = fileMenu
        let newItem = NSMenuItem(title: L("menu.new"),
                                 action: #selector(newDocument(_:)), keyEquivalent: "n")
        newItem.target = self
        fileMenu.addItem(newItem)
        let openItem = NSMenuItem(title: L("menu.open"),
                                  action: #selector(openDocument(_:)), keyEquivalent: "o")
        openItem.target = self
        fileMenu.addItem(openItem)
        // 複数のログを時刻で1本に束ねて開く
        let mergeItem = NSMenuItem(title: L("menu.openMerged"),
                                   action: #selector(openMergedByTime(_:)), keyEquivalent: "O")
        mergeItem.keyEquivalentModifierMask = [.command, .shift]
        mergeItem.target = self
        fileMenu.addItem(mergeItem)
        // 遠隔の 1 本を見る（B5）。手元のビューアとは別の面が開く。
        let remoteItem = NSMenuItem(title: L("menu.openRemote"),
                                    action: #selector(openRemote(_:)), keyEquivalent: "o")
        remoteItem.keyEquivalentModifierMask = [.command, .control]
        remoteItem.target = self
        fileMenu.addItem(remoteItem)
        // ターミナルや AI の回答からコピーしたパスを貼り付けて開く。
        let pathItem = NSMenuItem(title: L("menu.openByPath"),
                                   action: #selector(openByPath(_:)), keyEquivalent: "o")
        pathItem.keyEquivalentModifierMask = [.command, .option]
        pathItem.target = self
        fileMenu.addItem(pathItem)
        // 手元のフォルダをツリーで歩く（ファイル名で絞って開ける）
        let folderItem = NSMenuItem(title: L("menu.openFolder"),
                                    action: #selector(openFolder(_:)), keyEquivalent: "o")
        folderItem.keyEquivalentModifierMask = [.command, .option, .shift]
        folderItem.target = self
        fileMenu.addItem(folderItem)
        let clearHistoryItem = NSMenuItem(title: L("menu.clearRemoteHistory"),
                                          action: #selector(clearRemoteHistory(_:)), keyEquivalent: "")
        clearHistoryItem.target = self
        fileMenu.addItem(clearHistoryItem)
        // 最近使った項目（サブメニューは開くたびに menuNeedsUpdate で再構築）
        let recentItem = NSMenuItem(title: L("menu.openRecent"), action: nil, keyEquivalent: "")
        let recent = NSMenu(title: L("menu.openRecent"))
        recent.delegate = self
        recentItem.submenu = recent
        fileMenu.addItem(recentItem)
        self.recentMenu = recent
        // 閉じたファイルを開き直す（スタック方式・押すたびに直近の 1 件）
        let reopenClosedItem = NSMenuItem(title: L("menu.reopenClosed"),
                                          action: #selector(performReopenClosedDocument(_:)), keyEquivalent: "t")
        reopenClosedItem.keyEquivalentModifierMask = [.command, .shift]
        reopenClosedItem.target = self
        fileMenu.addItem(reopenClosedItem)
        fileMenu.addItem(.separator())
        let saveItem = NSMenuItem(title: L("menu.save"),
                                  action: #selector(performSave(_:)), keyEquivalent: "s")
        saveItem.target = self
        fileMenu.addItem(saveItem)
        let saveAsItem = NSMenuItem(title: L("menu.saveAs"),
                                    action: #selector(performSaveAs(_:)), keyEquivalent: "S")
        saveAsItem.keyEquivalentModifierMask = [.command, .shift]
        saveAsItem.target = self
        fileMenu.addItem(saveAsItem)
        let revertItem = NSMenuItem(title: L("menu.revert"),
                                    action: #selector(performRevert(_:)), keyEquivalent: "")
        revertItem.target = self
        fileMenu.addItem(revertItem)
        // エンコーディングを指定して開き直す（自動判定ミスの文字化けを直す）
        let reopenItem = NSMenuItem(title: L("menu.reopenWithEncoding"), action: nil, keyEquivalent: "")
        let reopenMenu = NSMenu(title: L("menu.reopenWithEncoding"))
        for (i, enc) in DetectedEncoding.selectable.enumerated() {
            let it = NSMenuItem(title: enc.displayName,
                                action: #selector(reopenWithEncoding(_:)), keyEquivalent: "")
            it.tag = i
            it.target = self
            reopenMenu.addItem(it)
        }
        reopenItem.submenu = reopenMenu
        fileMenu.addItem(reopenItem)
        // テキストエンコーディング（保存時に書き出すエンコードを設定。反映は次の保存で）
        let encItem = NSMenuItem(title: L("menu.textEncoding"), action: nil, keyEquivalent: "")
        let encMenu = NSMenu(title: L("menu.textEncoding"))
        for (i, enc) in DetectedEncoding.selectable.enumerated() {
            let it = NSMenuItem(title: enc.displayName,
                                action: #selector(setSaveEncoding(_:)), keyEquivalent: "")
            it.tag = i
            it.target = self
            encMenu.addItem(it)
        }
        encItem.submenu = encMenu
        fileMenu.addItem(encItem)
        fileMenu.addItem(.separator())
        // プリント（ダイアログの「PDF ▸ PDF として保存」で PDF 出力も兼ねる）。
        let printItem = NSMenuItem(title: L("menu.print"),
                                   action: #selector(performPrint(_:)), keyEquivalent: "p")
        printItem.target = self
        fileMenu.addItem(printItem)
        fileMenu.addItem(.separator())
        let closeItem = NSMenuItem(title: L("menu.close"),
                                   action: #selector(performCloseDocument(_:)), keyEquivalent: "w")
        closeItem.target = self
        fileMenu.addItem(closeItem)

        // 編集メニュー（検索）
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: L("menu.edit"))
        editMenuItem.submenu = editMenu
        // アンドゥ／リドゥ（⌘Z / ⌘⇧Z）: target nil でレスポンダチェーン（NSTextView）へ。
        let undoItem = NSMenuItem(title: L("menu.undo"),
                                  action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(undoItem)
        let redoItem = NSMenuItem(title: L("menu.redo"),
                                  action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        // 切り取り／コピー／貼り付け／全選択: target nil でレスポンダチェーンへ
        // （編集ペインは NSTextView、ビューアはコピーのみ DocumentView が処理）。
        let cutItem = NSMenuItem(title: L("menu.cut"),
                                 action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(cutItem)
        let copyItem = NSMenuItem(title: L("menu.copy"),
                                  action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(copyItem)
        let pasteItem = NSMenuItem(title: L("menu.paste"),
                                   action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(pasteItem)
        let selectAllItem = NSMenuItem(title: L("menu.selectAll"),
                                       action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(selectAllItem)
        // クリップボード履歴（簡易・B6）: 開くたびに menuNeedsUpdate で再構築、選ぶと貼り付け。
        // ツールバー（既定オフ）からも同じ作り方のメニューを引く（`makeClipboardHistoryMenu`）。
        let clipboardHistoryItem = NSMenuItem(title: L("menu.clipboardHistory"), action: nil, keyEquivalent: "")
        clipboardHistoryItem.submenu = makeClipboardHistoryMenu()
        editMenu.addItem(clipboardHistoryItem)
        editMenu.addItem(.separator())
        let findItem = NSMenuItem(title: L("menu.find"),
                                  action: #selector(performFind(_:)), keyEquivalent: "f")
        findItem.target = self
        editMenu.addItem(findItem)
        let findNextItem = NSMenuItem(title: L("menu.findNext"),
                                      action: #selector(performFindNext(_:)), keyEquivalent: "g")
        findNextItem.target = self
        editMenu.addItem(findNextItem)
        let findPrevItem = NSMenuItem(title: L("menu.findPrev"),
                                      action: #selector(performFindPrev(_:)), keyEquivalent: "g")
        findPrevItem.keyEquivalentModifierMask = [.command, .shift]
        findPrevItem.target = self
        editMenu.addItem(findPrevItem)

        // 一致行の前後も出す（grep -C）。絞り込んだまま前後を伸び縮みさせられるように
        // キーボードからも触れる（検索バーの「±」欄と同じ値を動かす）。
        let moreContext = NSMenuItem(title: L("menu.contextMore"),
                                     action: #selector(increaseFilterContext(_:)), keyEquivalent: "]")
        moreContext.keyEquivalentModifierMask = [.command, .option]
        moreContext.target = self
        editMenu.addItem(moreContext)
        let lessContext = NSMenuItem(title: L("menu.contextLess"),
                                     action: #selector(decreaseFilterContext(_:)), keyEquivalent: "[")
        lessContext.keyEquivalentModifierMask = [.command, .option]
        lessContext.target = self
        editMenu.addItem(lessContext)

        // マルチカーソル（小ファイルの編集ペインのみ。⌘クリックでも足せる）。
        editMenu.addItem(.separator())
        let caretAbove = NSMenuItem(title: L("menu.addCaretAbove"),
                                    action: #selector(addCaretAbove(_:)), keyEquivalent: "\u{F700}")
        caretAbove.keyEquivalentModifierMask = [.command, .option]
        caretAbove.target = self
        editMenu.addItem(caretAbove)
        let caretBelow = NSMenuItem(title: L("menu.addCaretBelow"),
                                    action: #selector(addCaretBelow(_:)), keyEquivalent: "\u{F701}")
        caretBelow.keyEquivalentModifierMask = [.command, .option]
        caretBelow.target = self
        editMenu.addItem(caretBelow)
        let nextOccurrence = NSMenuItem(title: L("menu.selectNextOccurrence"),
                                        action: #selector(selectNextOccurrence(_:)), keyEquivalent: "d")
        nextOccurrence.target = self
        editMenu.addItem(nextOccurrence)

        // 書式メニュー（編集ツールボックス：選択テキストの変換）
        let formatMenuItem = NSMenuItem()
        mainMenu.addItem(formatMenuItem)
        let formatMenu = NSMenu(title: L("menu.format"))
        formatMenuItem.submenu = formatMenu
        // 分類ごとのサブメニュー（全部を並べると長すぎる）。
        func addSubmenu(_ titleKey: String, _ transforms: [TextTransform]) -> NSMenu {
            let parent = NSMenuItem(title: L(titleKey), action: nil, keyEquivalent: "")
            let sub = NSMenu(title: L(titleKey))
            for t in transforms {
                let it = NSMenuItem(title: L(t.localizationKey),
                                    action: #selector(applyTextTransform(_:)), keyEquivalent: "")
                it.tag = t.rawValue
                it.target = self
                sub.addItem(it)
            }
            parent.submenu = sub
            formatMenu.addItem(parent)
            return sub
        }
        let lineMenu = addSubmenu("toolbox.lines", TextTransform.lineGroup)
        _ = addSubmenu("toolbox.case", TextTransform.caseGroup)
        _ = addSubmenu("toolbox.encoding", TextTransform.encodingGroup)
        _ = addSubmenu("toolbox.dateTime", TextTransform.dateTimeGroup)
        _ = addSubmenu("toolbox.japanese", TextTransform.dakutenGroup)
        lineMenu.addItem(.separator())
        formatMenu.addItem(.separator())
        // 桁ガイドの割り付けに全行を揃える（1 行目を Tab で整えたら、残りをこれで）。
        // ⌥Tab。**Tab＝この行、⌥Tab＝全行**——手がキーボードにあるうちに済ませられる。
        // メニューにも出しておく（探しに来た人が見つけられるように）。
        let alignItem = NSMenuItem(title: L("menu.alignToColumnGuides"),
                                   action: #selector(alignToColumnGuides(_:)), keyEquivalent: "\t")
        alignItem.keyEquivalentModifierMask = [.option]
        alignItem.target = self
        formatMenu.addItem(alignItem)
        // 連番と行の分割はパラメータを取るのでダイアログ付き（分割は連結の逆操作）。
        let numberItem = NSMenuItem(title: L("menu.format.numberLines"),
                                    action: #selector(numberLines(_:)), keyEquivalent: "")
        numberItem.target = self
        lineMenu.addItem(numberItem)
        let splitItem = NSMenuItem(title: L("menu.format.splitLines"),
                                   action: #selector(splitLines(_:)), keyEquivalent: "")
        splitItem.target = self
        lineMenu.addItem(splitItem)
        formatMenu.addItem(.separator())
        // 選択を外部コマンドに通して置換（sort / jq / sed … その場フィルタ）。
        let filterItem = NSMenuItem(title: L("menu.format.filter"),
                                    action: #selector(filterThroughCommand(_:)), keyEquivalent: "r")
        filterItem.keyEquivalentModifierMask = [.command, .option]
        filterItem.target = self
        formatMenu.addItem(filterItem)
        formatMenu.addItem(.separator())
        let toolboxItem = NSMenuItem(title: L("menu.format.openToolbox"),
                                     action: #selector(openToolbox(_:)), keyEquivalent: "t")
        toolboxItem.keyEquivalentModifierMask = [.command, .option]
        toolboxItem.target = self
        formatMenu.addItem(toolboxItem)

        // 表示メニュー（末尾追従）
        let viewMenuItem = NSMenuItem()
        mainMenu.addItem(viewMenuItem)
        let viewMenu = NSMenu(title: L("menu.view"))
        viewMenuItem.submenu = viewMenu

        let inspectorItem = NSMenuItem(title: L("menu.toggleInspector"),
                                       action: #selector(performToggleInspector(_:)), keyEquivalent: "i")
        inspectorItem.keyEquivalentModifierMask = [.command, .option]
        inspectorItem.target = self
        viewMenu.addItem(inspectorItem)
        viewMenu.addItem(.separator())

        let gotoItem = NSMenuItem(title: L("menu.gotoLine"),
                                  action: #selector(performGoToLine(_:)), keyEquivalent: "l")
        gotoItem.target = self
        viewMenu.addItem(gotoItem)

        // しおり —— 行ジャンプの隣。どちらも「どこへ行くか」の道具。
        let markItem = NSMenuItem(title: L("menu.toggleBookmark"),
                                  action: #selector(performToggleBookmark(_:)), keyEquivalent: "b")
        markItem.target = self
        viewMenu.addItem(markItem)
        // 行き来は `⌘;` / `⇧⌘;`。しおりは**付けるより行き来するほうが回数が多い**ので、
        // 移動側を 2 打鍵にする（⌥⌘B / ⌥⇧⌘B は 3・4 打鍵で、往復の道具には重い）。
        //
        // `;` にしたのは **JIS 配列でも無シフトで押せる**から。`'` は JIS では Shift+7 で、
        // 実質 4 打鍵になる（作者の環境が JIS）。矢印（⌥⌘↑↓）はマルチカーソルで埋まっている。
        // 「次 → Shift で戻る」の並びは検索の ⌘G / ⇧⌘G と同じ形。
        let nextMark = NSMenuItem(title: L("menu.nextBookmark"),
                                  action: #selector(performNextBookmark(_:)), keyEquivalent: ";")
        nextMark.target = self
        viewMenu.addItem(nextMark)
        let prevMark = NSMenuItem(title: L("menu.prevBookmark"),
                                  action: #selector(performPrevBookmark(_:)), keyEquivalent: ";")
        prevMark.keyEquivalentModifierMask = [.command, .shift]
        prevMark.target = self
        viewMenu.addItem(prevMark)

        viewMenu.addItem(.separator())
        // フォント拡大縮小
        let zoomIn = NSMenuItem(title: L("menu.zoomIn"),
                                action: #selector(performZoomIn(_:)), keyEquivalent: "+")
        zoomIn.target = self
        viewMenu.addItem(zoomIn)
        let zoomOut = NSMenuItem(title: L("menu.zoomOut"),
                                 action: #selector(performZoomOut(_:)), keyEquivalent: "-")
        zoomOut.target = self
        viewMenu.addItem(zoomOut)
        let zoomReset = NSMenuItem(title: L("menu.zoomReset"),
                                   action: #selector(performZoomReset(_:)), keyEquivalent: "0")
        zoomReset.target = self
        viewMenu.addItem(zoomReset)
        viewMenu.addItem(.separator())
        let follow = NSMenuItem(title: L("menu.follow"),
                                action: #selector(performFollow(_:)), keyEquivalent: "f")
        follow.keyEquivalentModifierMask = [.command, .option]
        follow.target = self
        viewMenu.addItem(follow)
        self.followItem = follow

        // 構造化表示（CSV/TSV/NDJSON の読み取り専用整形）
        viewMenu.addItem(.separator())
        let structMenu = NSMenu(title: L("menu.structured"))
        let offItem = NSMenuItem(title: L("menu.structured.off"),
                                 action: #selector(setStructuredMode(_:)), keyEquivalent: "")
        offItem.tag = -1; offItem.target = self
        structMenu.addItem(offItem)
        structMenu.addItem(.separator())
        for (i, m) in StructuredMode.allCases.enumerated() {
            let it = NSMenuItem(title: L("menu.structured.\(m.rawValue)"),
                                action: #selector(setStructuredMode(_:)), keyEquivalent: "")
            it.tag = i; it.target = self
            structMenu.addItem(it)
        }
        let structItem = NSMenuItem(title: L("menu.structured"), action: nil, keyEquivalent: "")
        structItem.submenu = structMenu
        viewMenu.addItem(structItem)

        // JSON その場クエリ（jmespath 相当・結果は揮発）。
        let queryItem = NSMenuItem(title: L("menu.jsonquery"),
                                   action: #selector(toggleJsonQuery(_:)), keyEquivalent: "j")
        queryItem.keyEquivalentModifierMask = [.command, .option]
        queryItem.target = self
        viewMenu.addItem(queryItem)

        // 桁ルーラー（固定長データを数える）。区切り文字が無い形式は構造化表示が効かない。
        viewMenu.addItem(.separator())
        let rulerItem = NSMenuItem(title: L("menu.columnRuler"),
                                   action: #selector(toggleColumnRuler(_:)), keyEquivalent: "k")
        rulerItem.keyEquivalentModifierMask = [.command, .option]
        rulerItem.target = self
        viewMenu.addItem(rulerItem)
        // 仕様書を持っている人のための入口（クリックで置くのは仕様書が無いとき）。
        let fieldsItem = NSMenuItem(title: L("menu.columnRuler.fields"),
                                    action: #selector(editColumnFields(_:)), keyEquivalent: "k")
        fieldsItem.keyEquivalentModifierMask = [.command, .option, .shift]
        fieldsItem.target = self
        viewMenu.addItem(fieldsItem)
        let clearGuidesItem = NSMenuItem(title: L("menu.columnRuler.clearGuides"),
                                         action: #selector(clearColumnGuides(_:)), keyEquivalent: "")
        clearGuidesItem.target = self
        viewMenu.addItem(clearGuidesItem)

        // 動かした浮きパネル（検索バー・各バナー）を既定位置へ戻す。
        let resetOverlays = NSMenuItem(title: L("menu.resetOverlays"),
                                       action: #selector(resetOverlayPositions(_:)), keyEquivalent: "")
        resetOverlays.target = self
        viewMenu.addItem(resetOverlays)

        // 比較（diff）。入口は 4 つあるが、行き先は同じ DiffViewer。
        viewMenu.addItem(.separator())
        let diffMenu = NSMenu(title: L("menu.compare"))
        let cmpFiles = NSMenuItem(title: L("menu.compare.files"),
                                  action: #selector(compareFiles(_:)), keyEquivalent: "d")
        cmpFiles.keyEquivalentModifierMask = [.command, .shift]
        cmpFiles.target = self
        diffMenu.addItem(cmpFiles)
        let cmpOpen = NSMenuItem(title: L("menu.compare.openDocs"),
                                 action: #selector(compareOpenDocuments(_:)), keyEquivalent: "")
        cmpOpen.target = self
        diffMenu.addItem(cmpOpen)
        let cmpClip = NSMenuItem(title: L("menu.compare.clipboard"),
                                 action: #selector(compareWithClipboard(_:)), keyEquivalent: "")
        cmpClip.target = self
        diffMenu.addItem(cmpClip)
        let cmpURL = NSMenuItem(title: L("menu.compare.url"),
                                action: #selector(compareWithURL(_:)), keyEquivalent: "")
        cmpURL.target = self
        diffMenu.addItem(cmpURL)
        diffMenu.addItem(.separator())
        let nextHunk = NSMenuItem(title: L("menu.compare.next"),
                                  action: #selector(nextDifference(_:)), keyEquivalent: "]")
        nextHunk.keyEquivalentModifierMask = [.command, .shift]
        nextHunk.target = self
        diffMenu.addItem(nextHunk)
        let prevHunk = NSMenuItem(title: L("menu.compare.previous"),
                                  action: #selector(previousDifference(_:)), keyEquivalent: "[")
        prevHunk.keyEquivalentModifierMask = [.command, .shift]
        prevHunk.target = self
        diffMenu.addItem(prevHunk)

        // 「フォーマットを比較」。上の 4 つは「何と比べるか」＝入口、これは「どう比べるか」＝モード。
        // 同じ並びに 5 つ目として置くと入口と比べ方が混ざる（入口 × 比べ方で項目が倍になる）ので、
        // 段を分けて置く。
        diffMenu.addItem(.separator())
        let formatCompare = NSMenuItem(title: L("menu.compare.format"),
                                       action: #selector(toggleFormatCompare(_:)), keyEquivalent: "f")
        formatCompare.keyEquivalentModifierMask = [.command, .shift]
        formatCompare.target = self
        diffMenu.addItem(formatCompare)

        diffMenu.addItem(.separator())
        let adopt = NSMenuItem(title: L("menu.compare.adopt"),
                               action: #selector(adoptHunk(_:)), keyEquivalent: String(UnicodeScalar(NSRightArrowFunctionKey)!))
        adopt.keyEquivalentModifierMask = [.option]
        adopt.target = self
        diffMenu.addItem(adopt)
        let revert = NSMenuItem(title: L("menu.compare.revert"),
                                action: #selector(revertHunk(_:)), keyEquivalent: String(UnicodeScalar(NSLeftArrowFunctionKey)!))
        revert.keyEquivalentModifierMask = [.option]
        revert.target = self
        diffMenu.addItem(revert)
        let saveMerged = NSMenuItem(title: L("menu.compare.saveMerged"),
                                    action: #selector(saveMergedResult(_:)), keyEquivalent: "")
        saveMerged.target = self
        diffMenu.addItem(saveMerged)

        let diffItem = NSMenuItem(title: L("menu.compare"), action: nil, keyEquivalent: "")
        diffItem.submenu = diffMenu
        viewMenu.addItem(diffItem)

        // ウインドウメニュー（Minimize / Zoom ＋ 開いているウィンドウ一覧を AppKit が自動追記）
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: L("menu.window"))
        windowMenuItem.submenu = windowMenu
        // target nil でレスポンダチェーン（キーウィンドウ）へ委譲。
        let minimize = NSMenuItem(title: L("menu.minimize"),
                                  action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(minimize)
        let zoomWindow = NSMenuItem(title: L("menu.zoomWindow"),
                                    action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(zoomWindow)
        windowMenu.addItem(.separator())
        let bringAllToFront = NSMenuItem(title: L("menu.bringAllToFront"),
                                         action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowMenu.addItem(bringAllToFront)
        NSApp.windowsMenu = windowMenu   // 以降、開いているウィンドウがここに自動で並ぶ。

        // ヘルプメニュー
        let helpMenuItem = NSMenuItem()
        mainMenu.addItem(helpMenuItem)
        let helpMenu = NSMenu(title: L("menu.help"))
        helpMenuItem.submenu = helpMenu
        let appHelp = NSMenuItem(title: L("menu.appHelp", AppInfo.name),
                                 action: #selector(openHelp(_:)), keyEquivalent: "?")
        appHelp.target = self
        helpMenu.addItem(appHelp)
        let terminalHelp = NSMenuItem(title: L("menu.terminalHelp"), action: #selector(showTerminalHelp(_:)), keyEquivalent: "")
        terminalHelp.target = self
        helpMenu.addItem(terminalHelp)
        // 要望の受け口と公開の一覧。宣言したバンドル（無料版）だけに出る。
        if AppInfo.requestFormURL != nil || AppInfo.requestListURL != nil {
            helpMenu.addItem(.separator())
        }
        if AppInfo.requestFormURL != nil {
            let send = NSMenuItem(title: L("menu.sendRequest"), action: #selector(sendRequest(_:)), keyEquivalent: "")
            send.target = self
            helpMenu.addItem(send)
        }
        if AppInfo.requestListURL != nil {
            let status = NSMenuItem(title: L("menu.requestStatus"), action: #selector(openRequestStatus(_:)), keyEquivalent: "")
            status.target = self
            helpMenu.addItem(status)
        }
        NSApp.helpMenu = helpMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func openHelp(_ sender: Any?) {
        NSWorkspace.shared.open(AppInfo.helpURL)
    }

    /// ターミナルから使う（`tail -f app.log | mreditor`）。コマンドの入れ方と使い方の例。
    /// 入れるコマンドは、このアプリの実行ファイルの実際の場所から作ってコピーできる。
    @objc private func showTerminalHelp(_ sender: Any?) {
        let exe = Bundle.main.executablePath ?? "/Applications/MrEditor.app/Contents/MacOS/MrEditor"
        let install = "sudo ln -sf \"\(exe)\" /usr/local/bin/mreditor"
        let alert = NSAlert()
        alert.messageText = L("terminalHelp.title")
        alert.informativeText = L("terminalHelp.body", install)
        alert.addButton(withTitle: L("terminalHelp.copy"))
        alert.addButton(withTitle: L("terminalHelp.close"))
        if alert.runModal() == .alertFirstButtonReturn {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(install, forType: .string)
        }
    }

    /// 要望を送る: GitHub の Issue フォームを、ブラウザで開く。バージョンと OS は最初から入っている。
    @objc private func sendRequest(_ sender: Any?) {
        guard let form = AppInfo.requestFormURL,
              let url = AppInfo.requestURL(form: form, version: AppInfo.version, os: AppInfo.osDescription()) else { return }
        NSWorkspace.shared.open(url)
    }

    /// 要望の状況: 公開の一覧（受付・検討中・採用・やらない（理由つき）…）を開く。
    @objc private func openRequestStatus(_ sender: Any?) {
        guard let base = AppInfo.requestListURL else { return }
        NSWorkspace.shared.open(AppInfo.requestListURL(base: base, japanese: L("lang.code") == "ja"))
    }

    @objc private func openPreferences(_ sender: Any?) {
        if preferencesController == nil { preferencesController = PreferencesWindowController() }
        preferencesController?.show()
    }
}
