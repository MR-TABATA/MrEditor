import AppKit

/// 小ファイル用の編集ペイン。ファイル全体をメモリに読み込み、`NSTextView` で
/// 編集する（アンドゥ・IME・選択・標準コピーは AppKit 標準機能に委ねる）。
///
/// 大ファイルは `LargeFileViewer`（mmap + スパース索引・読み取り専用）が担う。
/// 振り分けの閾値は `EditableViewer.sizeThreshold`。
final class EditableViewer: NSView, DocumentPane, NSTextViewDelegate {
    /// この閾値以下のファイルを編集ペインで開く（超過は読み取り専用ビューア）。
    static let sizeThreshold = 8 * 1024 * 1024

    private let scrollView = NSScrollView()
    private let textView = EditorTextView()
    /// このペインの編集履歴（窓ではなくペインごとに持つ。undoManager(for:) 参照）。
    private let paneUndoManager = UndoManager()
    private let jsonQueryBar = JsonQueryBar()
    /// 行番号ガター（config 連動で出し入れする）。
    private var lineNumberRuler: LineNumberRulerView!
    /// 行頭索引のキャッシュ（行番号ガターとステータスバーの「行:桁」が共有する）。
    /// 本文が変わったら捨てて、次に必要になったときに数え直す。
    private var lineIndexCache: LineStartIndex?
    /// クエリバー表示/非表示で本文の上端を切り替える（片方だけ有効化）。
    private var scrollTopToContainer: NSLayoutConstraint!
    private var scrollTopToBar: NSLayoutConstraint!

    // MARK: - 桁ルーラー（A）と桁ガイド（B）
    private let columnRuler = ColumnRulerView()
    private var columnRulerOn = false
    /// 構造化中に本文の上へ出す列名の帯（列幅の掴み手つき）。桁ルーラーと同じ場所を使う。
    private let structuredHeader = StructuredHeaderView()
    /// ルーラーを出す前の折り返し設定。**折り返したままでは桁が定まらない**ので出すときに
    /// 横スクロールへ切り替え、しまうときにここへ戻す。
    private var wrapBeforeColumnRuler: Bool?
    private var rulerTopToContainer: NSLayoutConstraint!
    private var rulerTopToBar: NSLayoutConstraint!
    private var scrollTopToRuler: NSLayoutConstraint!
    private var headerTopToContainer: NSLayoutConstraint!
    private var headerTopToBar: NSLayoutConstraint!
    private var scrollTopToHeader: NSLayoutConstraint!

    private(set) var fileURL: URL?
    private var encoding: DetectedEncoding = .utf8
    /// ユーザーが「開き直す」で明示したエンコード（自動判定に戻さないため、読み込み直しで引き継ぐ）。
    private var userChosenEncoding: DetectedEncoding?
    /// ファイルの改行コード。保存時に全文をこれへ揃える（NSTextView は改行を LF で挿入するため）。
    private var lineEnding: LineEnding = .lf
    private var byteSize = 0

    /// 未保存の変更があるか。
    private(set) var isDirty = false
    /// 変更状態が変わったときの通知（タイトルバーの edited 表示用）。
    var onDirtyChange: ((Bool) -> Void)?
    /// 未保存の新規ドキュメントのタブ名（先頭行から作る）が変わったとき。
    var onTitleChange: (() -> Void)?
    private var lastAutoTitle: String?

    /// 未保存の新規ドキュメントの、本文の先頭行から作ったタブ名。保存済み・本文が空なら nil。
    var autoTitle: String? {
        guard fileURL == nil, let storage = textView.textStorage?.mutableString else { return nil }
        return UntitledTitle.make(from: storage)   // 打鍵のたびに呼ばれる。先頭行の終わりまでしか読まない
    }

    private func notifyTitleIfChanged() {
        guard fileURL == nil else { return }
        let title = autoTitle
        guard title != lastAutoTitle else { return }
        lastAutoTitle = title
        onTitleChange?()
    }
    /// 保存が完了したときの通知（外部変更ウォッチャーへの同期・サイドバー更新用）。
    var onSaveCompleted: (() -> Void)?

    // MARK: - 未保存の本文の保護（DraftStore）
    //
    // 未保存の新規ドキュメントの本文は、ユーザーがまだどこにも保存していない唯一の写し。
    // 終了時にまとめて書くのでは、クラッシュ・強制終了・電源断で消える。打鍵のたびに
    // （デバウンスして）draft ファイルへ書き、落ちても直前まで残るようにする。

    /// この draft を保存するストア（テストでは一時ディレクトリのものを差し込む）。
    var draftStore: DraftStore = .shared
    /// 未保存の新規ドキュメントの本文が入る draft の id。保存済みファイルでは nil。
    private(set) var draftID: String?
    /// 打鍵のたびに書かず、この間隔だけ落ち着いてから書く。
    private var draftSaveTimer: Timer?
    private static let draftDebounce: TimeInterval = 1.0

    var onStateChange: ((ViewerState) -> Void)?
    var onSearchState: ((Int, Int, Bool, Int, Bool, Bool) -> Void)?
    var onDropFiles: (([URL]) -> Void)?
    var onDecomposedPaste: ((Int) -> Void)?

    // 検索は素の編集状態でのみ（構造化／整形／クエリ中は読み取り専用の見た目で、
    // 置換の行き先が本文でなくなるため）。末尾追従は巨大ファイル閲覧の機能なので出さない。
    var supportsSearch: Bool { structuredFormatter == nil && !jsonPrettyActive && !jsonQueryActive }
    var supportsFollow: Bool { false }
    /// 「一致行だけ表示」は本文を一致行だけに差し替える読み取り専用の見せ方。
    /// 素の編集状態でだけ受ける（構造化／整形／クエリ中は既に本文が差し替わっている）。
    var supportsSearchFilter: Bool { structuredFormatter == nil && !jsonPrettyActive && !jsonQueryActive }
    /// 一致行だけ表示の最中は読み取り専用＝置換の行き先が本文でなくなるので受けない。
    var supportsReplace: Bool { canEdit }
    /// 整形/クエリ中と、一致行だけ表示の間は読み取り専用。
    var canEdit: Bool { structuredFormatter == nil && !jsonPrettyActive && !jsonQueryActive && preFilterText == nil }

    // MARK: - 構造化表示（読み取り専用の整形ビュー）
    private var structuredFormatter: TabularFormatter?
    /// JSON 整形（単一ドキュメントの字下げ）が有効か。CSV/TSV/NDJSON と違い列指向でないため別フラグ。
    private var jsonPrettyActive = false
    /// JSON クエリ窓が有効か（結果を読み取り専用で表示中）。
    private var jsonQueryActive = false
    /// 構造化 ON 前の本文（OFF で復元）。
    private var preStructuredText: String?

    // MARK: - 一致行だけ表示（フィルタ／live grep）
    //
    // 巨大ファイル側は可視行を自前で描くので「一致行だけ描く」で済むが、
    // こちらは `NSTextView` に本文を載せているので、**一致行だけの本文に差し替える**。
    // 構造化表示と同じやり方（元本文を退避して読み取り専用にする）に揃えてある。
    // 保存・行数・draft は必ず `logicalText`＝元の本文を見る。ここを間違えると
    // 「フィルタしたまま保存したら他の行が消えた」という最悪の壊し方になる。

    /// フィルタ ON 前の本文（OFF で復元）。nil ならフィルタしていない。
    private var preFilterText: String?
    /// 表示している各行が、元の本文の何行目だったか（0 始まり）。ガターに元の番号を出すため。
    /// 前後 N 行を出しているときは文脈行も含む＝**一致行とは限らない**。
    private var filterLineNumbers: [Int] = []
    /// そのうち実際に一致した行（0 始まり）。
    private var filterMatchedLineNumbers: [Int] = []
    /// 一致行の前後に足す行数（`grep -C`）。
    private var contextLines = AppSettings.filterContextLines
    /// いまの絞り込みが時間帯の指定（`showOnlyLines`）由来か。真なら前後 N 行を足さない。
    private var filterIsExplicit = false
    var supportsStructured: Bool { true }
    var supportsJsonReformat: Bool { true }   // 全文を保持する小ファイルペインなので単一 JSON 整形が可能
    var structuredMode: StructuredMode? { jsonPrettyActive ? .json : structuredFormatter?.mode }
    var structuredColumnNames: [String] { structuredFormatter?.columns.map(\.key) ?? [] }
    /// フィルタ中の一致行（0 始まり）。**表示行ではなく一致行**を返す
    var filterMatchLines: [Int]? { preFilterText != nil ? filterMatchedLineNumbers : nil }

    // MARK: - 列数不一致の検出とジャンプ
    var columnMismatchCount: Int {
        return mismatchedLineNumbers.count
    }
    var onColumnMismatchChange: ((Int) -> Void)?
    private var mismatchedLineNumbers: [Int] = []
    private var lastMismatchJumpIndex: Int = -1

    func jumpToNextMismatchLine() {
        guard !mismatchedLineNumbers.isEmpty else { return }
        lastMismatchJumpIndex = (lastMismatchJumpIndex + 1) % mismatchedLineNumbers.count
        let targetLine = mismatchedLineNumbers[lastMismatchJumpIndex]
        goToLine(targetLine)
    }

    func jumpToPrevMismatchLine() {
        guard !mismatchedLineNumbers.isEmpty else { return }
        if lastMismatchJumpIndex <= 0 {
            lastMismatchJumpIndex = mismatchedLineNumbers.count - 1
        } else {
            lastMismatchJumpIndex -= 1
        }
        let targetLine = mismatchedLineNumbers[lastMismatchJumpIndex]
        goToLine(targetLine)
    }

    // MARK: - 構造化表示中のその場インライン行編集

    private let lineEditorBar = LineEditorBar()
    private var editingLineNumber: Int?

    private func startLineEditingForCurrentSelection() {
        guard structuredMode != nil else { return }
        let charIndex = textView.selectedRange().location
        let line0 = currentLineIndex().lineIndex(at: charIndex)
        let targetLine = line0 + 1
        guard let raw = lineText(targetLine) else { return }

        editingLineNumber = targetLine

        // 該当行の画面上の位置を計算
        if let lm = textView.layoutManager,
           let tc = textView.textContainer,
           let range = lineRange(targetLine) {
            let glyphRange = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let lineRect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
            let viewRect = textView.convert(lineRect, to: self)

            let barHeight: CGFloat = 34
            let barY = min(max(40, viewRect.minY - 2), bounds.height - barHeight - 10)
            lineEditorBar.frame = NSRect(x: 20, y: barY, width: max(300, bounds.width - 40), height: barHeight)
        } else {
            lineEditorBar.frame = NSRect(x: 20, y: 50, width: max(300, bounds.width - 40), height: 34)
        }

        addSubview(lineEditorBar) // 常に最前面へ
        lineEditorBar.isHidden = false
        lineEditorBar.beginEdit(line: targetLine, text: raw)
    }

    private func commitLineEditing(_ newText: String) {
        guard let line = editingLineNumber else { return }
        if replaceLine(line, with: newText) {
            AppSettings.playLineEditSound()
        }
        cancelLineEditing()
    }

    private func cancelLineEditing() {
        editingLineNumber = nil
        lineEditorBar.isHidden = true
        focusContent()
    }

    // MARK: - 検索・置換の状態
    //
    // 全文がメモリにあるので、巨大ファイル側（SearchEngine の非同期走査）と違い
    // その場で全一致を数え切れる。一致は UTF-16 レンジの配列として持ち、
    // ハイライトは可視範囲だけ temporary attribute で塗る（本文の属性は汚さない）。

    private var searchQuery = ""
    private var searchTerms: [String] = []
    private var searchRegex: NSRegularExpression?
    private var searchCaseSensitive = false
    private var searchRegexMode = false
    private var searchPreserveCase = false
    /// 正規表現が壊れている（検索バーに「不正」と出す）。
    private var searchInvalid = false
    /// 一致レンジ（本文順）。
    private var matches: [NSRange] = []
    /// 現在の一致（1 始まり。0＝まだ移動していない）。
    private var currentMatch = 0
    /// 数え切る上限。1 文字クエリで数百万一致になっても打鍵が止まらないように。
    /// 打ち鍵ごとに同期で数えるので、ここを外すと 8MB×1 文字で目に見えて詰まる。
    private static let matchCap = 200_000
    /// 上限で打ち切ったか（＝`matches.count` は総数でなく下限）。件数表示を「N 件以上」にする。
    private var matchesCapped = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true

        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.font = EditorFont.current()
        textView.textContainerInset = NSSize(width: 4, height: 6)
        applyParagraphStyle()

        // 横スクロールせず、テキストコンテナの幅をビューに追従させる（ワードラップ）。
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = self
        // 貼り付けた文字列に分離した濁点・半濁点があれば知らせる（書き換えない）。編集できない表示では通知しない。
        textView.onDecomposedPaste = { [weak self] n in
            guard let self, self.canEdit else { return }
            self.onDecomposedPaste?(n)
        }
        applyColors()

        scrollView.documentView = textView
        addSubview(scrollView)

        // 行番号ガター。スクロール・本文変更・設定変更で描き直す。
        let ruler = LineNumberRulerView(textView: textView)
        ruler.lineIndexProvider = { [weak self] in self?.currentLineIndex() ?? LineStartIndex("") }
        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = AppSettings.showLineNumbers
        ruler.onLineClick = { [weak self] in self?.gutterClicked(row: $0, clickCount: $1) }
        lineNumberRuler = ruler
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                               name: NSView.boundsDidChangeNotification,
                                               object: scrollView.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(filterContextChanged),
                                               name: .mrEditorFilterContextChanged, object: nil)

        jsonQueryBar.translatesAutoresizingMaskIntoConstraints = false
        jsonQueryBar.isHidden = true
        jsonQueryBar.onQueryChange = { [weak self] q in self?.runJsonQuery(q) }
        jsonQueryBar.onClose = { [weak self] in self?.closeJsonQuery() }
        addSubview(jsonQueryBar)

        columnRuler.translatesAutoresizingMaskIntoConstraints = false
        columnRuler.isHidden = true
        columnRuler.onToggleGuide = { [weak self] col in self?.toggleColumnGuide(col) }
        columnRuler.onMoveGuide = { [weak self] from, to in self?.moveColumnGuide(from, to: to) ?? false }
        textView.onFieldTab = { [weak self] backwards in self?.moveCaretToField(backwards: backwards) ?? false }
        textView.onAlignAll = { [weak self] in self?.alignToColumnGuides() ?? false }
        textView.onActivateLineEditing = { [weak self] in self?.startLineEditingForCurrentSelection() }
        lineEditorBar.isHidden = true
        lineEditorBar.onCommit = { [weak self] newText in self?.commitLineEditing(newText) }
        lineEditorBar.onCancel = { [weak self] in self?.cancelLineEditing() }
        addSubview(lineEditorBar)

        // 線を動かし終えたら、その桁割りへ字も動かす（要らなければ ⌘Z）。
        columnRuler.onGuideDragEnded = { [weak self] in self?.alignToColumnGuides() }
        structuredHeader.translatesAutoresizingMaskIntoConstraints = false
        structuredHeader.isHidden = true
        structuredHeader.onResize = { [weak self] i, w in self?.resizeStructuredColumn(i, to: w) }
        structuredHeader.onReorder = { [weak self] from, to in self?.reorderStructuredColumn(from, to) }
        addSubview(structuredHeader)
        addSubview(columnRuler)

        // 上から [クエリバー][桁ルーラー][本文]。出ているものだけが場所を取る。
        scrollTopToContainer = scrollView.topAnchor.constraint(equalTo: topAnchor)
        scrollTopToBar = scrollView.topAnchor.constraint(equalTo: jsonQueryBar.bottomAnchor)
        scrollTopToRuler = scrollView.topAnchor.constraint(equalTo: columnRuler.bottomAnchor)
        scrollTopToHeader = scrollView.topAnchor.constraint(equalTo: structuredHeader.bottomAnchor)
        headerTopToContainer = structuredHeader.topAnchor.constraint(equalTo: topAnchor)
        headerTopToBar = structuredHeader.topAnchor.constraint(equalTo: jsonQueryBar.bottomAnchor)
        rulerTopToContainer = columnRuler.topAnchor.constraint(equalTo: topAnchor)
        rulerTopToBar = columnRuler.topAnchor.constraint(equalTo: jsonQueryBar.bottomAnchor)
        NSLayoutConstraint.activate([
            jsonQueryBar.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            jsonQueryBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            jsonQueryBar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            jsonQueryBar.heightAnchor.constraint(equalToConstant: JsonQueryBar.height),
            columnRuler.leadingAnchor.constraint(equalTo: leadingAnchor),
            columnRuler.trailingAnchor.constraint(equalTo: trailingAnchor),
            columnRuler.heightAnchor.constraint(equalToConstant: ColumnRulerView.height),
            structuredHeader.leadingAnchor.constraint(equalTo: leadingAnchor),
            structuredHeader.trailingAnchor.constraint(equalTo: trailingAnchor),
            structuredHeader.heightAnchor.constraint(equalToConstant: StructuredHeaderView.height),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollTopToContainer,
        ])
    }

    // MARK: - 桁ルーラー（A）と桁ガイド（B）

    var supportsColumnRuler: Bool { true }
    var columnRulerVisible: Bool { columnRulerOn }
    var hasColumnGuides: Bool { !textView.columnGuides.isEmpty }

    func setColumnRulerVisible(_ on: Bool) {
        guard on != columnRulerOn else { return }
        columnRulerOn = on
        if on {
            // 折り返していると 1 行が複数行に割れて桁が定まらない。数えるために横スクロールへ。
            // 構造化表示中などで既に横スクロールなら触らない（戻すときに壊さないよう記録もしない）。
            if textView.textContainer?.widthTracksTextView == true {
                wrapBeforeColumnRuler = true
                setWrapMode(wrapped: false)
            }
        } else if wrapBeforeColumnRuler == true {
            wrapBeforeColumnRuler = nil
            // ルーラーを出している間に構造化表示などへ移っていたら、そちらの都合を壊さない。
            if canEdit { setWrapMode(wrapped: true) }
        }
        updateTopLayout()
        syncColumnRuler()
        textView.needsDisplay = true
    }

    func clearColumnGuides() {
        guard !textView.columnGuides.isEmpty else { return }
        textView.columnGuides.removeAll()
        columnGuidesChanged()
    }

    var columnGuideColumns: [Int] { textView.columnGuides.columns }

    func setColumnGuides(_ columns: [Int]) {
        let next = ColumnGuides(columns)
        guard next != textView.columnGuides else { return }
        textView.columnGuides = next
        columnGuidesChanged()
    }

    private func toggleColumnGuide(_ column: Int) {
        textView.columnGuides.toggle(column)
        columnGuidesChanged()
    }

    private func moveColumnGuide(_ from: Int, to: Int) -> Bool {
        guard textView.columnGuides.move(from, to: to) else { return false }
        columnGuidesChanged()
        return true
    }

    /// ガイドが変わったら、ルーラー・本文・**そのファイルの記憶**を揃える。
    /// 固定長表示中なら列の切れ目そのものが変わったので整形し直す。
    private func columnGuidesChanged() {
        columnRuler.guides = textView.columnGuides
        updateColumnGuideVisibility()
        textView.needsDisplay = true
        AppSettings.setColumnGuides(textView.columnGuides.columns, for: fileURL)
        if structuredFormatter?.mode == .fixedWidth { setStructuredMode(.fixedWidth) }
    }

    /// 開いたファイルに覚えてある項目定義を戻す。**覚えていたときはルーラーも出す**
    /// （黙って縦線だけが引かれていると、何の線か分からない）。
    private func restoreColumnGuides() {
        let remembered = AppSettings.columnGuides(for: fileURL)
        textView.columnGuides = ColumnGuides(remembered)
        columnRuler.guides = textView.columnGuides
        updateColumnGuideVisibility()
        if !remembered.isEmpty, !columnRulerOn { setColumnRulerVisible(true) }
    }

    /// クエリバー／桁ルーラーの有無に応じて本文の上端を張り替える。
    private func updateTopLayout() {
        let bar = !jsonQueryBar.isHidden
        // 構造化中は列名の帯を出す。桁ルーラーは**生の桁**の道具なので、整形後の表示では
        // 意味が変わってしまう（同じ場所を使い、どちらか一方だけを出す）。
        let header = structuredFormatter != nil
        structuredHeader.isHidden = !header
        columnRuler.isHidden = !columnRulerOn || header
        for c in [scrollTopToContainer, scrollTopToBar, scrollTopToRuler, scrollTopToHeader,
                  rulerTopToContainer, rulerTopToBar, headerTopToContainer, headerTopToBar] {
            c?.isActive = false
        }
        if header {
            (bar ? headerTopToBar : headerTopToContainer)?.isActive = true
            scrollTopToHeader.isActive = true
        } else if columnRulerOn {
            (bar ? rulerTopToBar : rulerTopToContainer)?.isActive = true
            scrollTopToRuler.isActive = true
        } else {
            (bar ? scrollTopToBar : scrollTopToContainer)?.isActive = true
        }
    }

    /// ヘッダ帯へ、いまの列と原点・スクロール量を送る（ルーラーと同じ値を使う）。
    private func syncStructuredHeader() {
        guard let fmt = structuredFormatter else { return }
        let font = textView.font ?? EditorFont.current()
        structuredHeader.columnWidth = EditorStyle.columnWidth(for: font)
        let offset = scrollView.contentView.bounds.origin.x
        structuredHeader.horizontalOffset = offset
        let textOriginInTextView = textView.textContainerOrigin.x
            + (textView.textContainer?.lineFragmentPadding ?? 0)
        structuredHeader.contentInset = textView.convert(NSPoint(x: textOriginInTextView, y: 0),
                                                         to: structuredHeader).x + offset
        let starts = fmt.columnStartColumns()
        structuredHeader.columns = zip(fmt.columns, starts).map {
            StructuredHeaderView.Column(name: $0.key, start: $1, width: $0.width)
        }
        structuredHeader.allowsReorder = (fmt.mode != .fixedWidth)
    }

    /// Tab で**次の項目の桁まで空白を詰める**（＝後ろの文字列がその桁へずれる）。詰めたら true。
    ///
    /// ワープロのタブ位置と同じ動き。固定長を打っている人が欲しいのは「キャレットが飛ぶ」
    /// ことではなく「**桁が揃う**」ことなので、字を送る。
    ///
    /// - **タブ文字ではなく空白**を入れる。固定長のファイルにタブが混ざると、他の道具で
    ///   読んだ瞬間に桁が崩れる。
    /// - 桁は**表示幅**（全角＝2）で数える。文字数で数えると、全角を含む行だけズレる。
    /// - ⇧Tab は逆で、**前の項目の桁まで詰めた空白を取り除く**（空白以外は消さない）。
    private func moveCaretToField(backwards: Bool) -> Bool {
        let guides = textView.columnGuides
        guard canEdit else { return false }
        // **切れ目がまだ無ければ、Tab がそこに引く。**
        // ルーラーを先に出して目盛りをクリックする、という前段を無くすためにここで受ける
        // （打つ → Tab → 打つ → Tab、だけで桁割りができる）。
        guard guides.hasFieldBoundaries else { return createFieldBoundaryAtCaret(backwards: backwards) }
        let text = textView.string as NSString
        let caret = textView.selectedRange().location
        let lineRange = text.lineRange(for: NSRange(location: min(caret, text.length), length: 0))
        let lineStart = lineRange.location
        let line = text.substring(with: lineRange).replacingOccurrences(of: "\n", with: "")
        let column = Self.displayColumn(of: caret - lineStart, in: line)

        if backwards {
            guard let target = guides.previousFieldStart(before: column) else { return true }
            // 直前が空白の間だけ、前の項目の桁まで削る。**字は消さない。**
            let targetOffset = lineStart + Self.utf16Offset(ofColumn: target, in: line)
            var from = caret
            while from > targetOffset, text.substring(with: NSRange(location: from - 1, length: 1)) == " " {
                from -= 1
            }
            guard from < caret else {
                textView.setSelectedRange(NSRange(location: max(targetOffset, lineStart), length: 0))
                emitState()
                return true
            }
            replaceForFieldTab(NSRange(location: from, length: caret - from), with: "")
            return true
        }

        guard let target = guides.nextFieldStart(after: column) else {
            return createFieldBoundaryAtCaret(backwards: false)   // 右端でも同じ＝そこに切れ目
        }
        let pad = String(repeating: " ", count: max(1, target - column))
        replaceForFieldTab(NSRange(location: caret, length: 0), with: pad)
        return true
    }

    /// キャレットの桁に切れ目を引く（Tab で桁割りを作っていく道）。
    ///
    /// **線もルーラーも、Tab が用意する。** 引いた瞬間に折り返しを切ってルーラーを出す
    /// （折り返したままだと線が引けず、ルーラーが無いと後から掴んで直せない）。
    /// ⇧Tab では作らない（戻る操作で増やさない）。
    private func createFieldBoundaryAtCaret(backwards: Bool) -> Bool {
        guard !backwards else { return false }
        let text = textView.string as NSString
        let caret = textView.selectedRange().location
        let lineRange = text.lineRange(for: NSRange(location: min(caret, text.length), length: 0))
        let line = text.substring(with: lineRange).replacingOccurrences(of: "\n", with: "")
        let column = Self.displayColumn(of: caret - lineRange.location, in: line)
        guard column > 1 else { return false }                       // 行頭は切れ目にならない
        guard !textView.columnGuides.columns.contains(column) else { return true }   // 二度押しは無視
        textView.columnGuides.insert(column)
        columnGuidesChanged()
        if !columnRulerOn { setColumnRulerVisible(true) }            // 引いた線が見えるように
        emitState()
        return true
    }

    /// ルーラーの右端に出す一言。**⌥Tab を押すと実際に変わる行があるときだけ**出す。
    /// 揃え終われば消える（出しっぱなしは景色になって読まれない）。
    private func alignHint() -> String? {
        let guides = textView.columnGuides
        guard guides.hasFieldBoundaries, canEdit else { return nil }
        // 先頭の何行かで足りる（8MB を打鍵のたびに組み直さない）。
        let sample: [String] = Array(textView.string.components(separatedBy: "\n").prefix(200))
        guard ColumnAlign.needsAlignment(sample, to: guides.fieldStarts) else { return nil }
        return L("columnRuler.alignHint")
    }

    /// 桁ガイドの割り付けに、選択範囲（無ければ全文）を揃える。1 アンドゥ。
    ///
    /// **1 行目を Tab で整えたら、残りを同じ桁へ**——これが無いと、桁を決めた後に
    /// 何百行を手で揃えることになり、結局 `awk` を開くことになる。
    @discardableResult
    func alignToColumnGuides() -> Bool {
        guard canEdit else { return false }
        // **切れ目が無ければ、中身から作る。** 「先にルーラーを出して線を引く」を
        // 前提にすると、順番を知っている人しか使えない。いきなり ⌥Tab で通す。
        if !textView.columnGuides.hasFieldBoundaries {
            let sample: [String] = Array(textView.string.components(separatedBy: "\n").prefix(1000))
            let starts = ColumnAlign.inferFieldStarts(from: sample)
            guard starts.count >= 2 else { return false }
            // 1 桁目は切れ目ではない（そこは最初の項目の先頭）。線を引くと本文の左端に
            // 縦棒が立って邪魔になるだけなので落とす。
            let before = (textView.columnGuides, columnRulerOn)
            textView.columnGuides = ColumnGuides(starts.filter { $0 > 1 })
            columnGuidesChanged()
            if !columnRulerOn { setColumnRulerVisible(true) }   // 引いた線が見えるように
            registerGuideUndo(before)   // ⌘Z で線とルーラーも戻す
        }
        let guides = textView.columnGuides
        let text = textView.string as NSString
        let selection = textView.selectedRange()
        // 選択があるときは、その選択が掛かっている行を丸ごと対象にする（行の途中で切らない）。
        let range = selection.length > 0 ? text.lineRange(for: selection) : NSRange(location: 0, length: text.length)
        let source = text.substring(with: range)
        let aligned = ColumnAlign.align(source, to: guides.fieldStarts)
        guard aligned != source else { return false }
        guard textView.shouldChangeText(in: range, replacementString: aligned) else { return false }
        textView.textStorage?.replaceCharacters(in: range, with: aligned)
        textView.didChangeText()
        textView.setSelectedRange(NSRange(location: range.location, length: (aligned as NSString).length))
        invalidateLineIndex()
        emitState()
        return true
    }

    /// 「揃える」が自動で引いた線とルーラーを、取り消し（やり直し）できるようにする。
    /// 本文も書き換わったときは、同じ回のイベントなので ⌘Z 1 回でまとめて戻る。
    private func registerGuideUndo(_ state: (ColumnGuides, Bool)) {
        paneUndoManager.registerUndo(withTarget: self) { viewer in
            let current = (viewer.textView.columnGuides, viewer.columnRulerOn)
            viewer.textView.columnGuides = state.0
            viewer.columnGuidesChanged()
            viewer.setColumnRulerVisible(state.1)
            viewer.registerGuideUndo(current)
        }
    }

    /// Tab の詰め／削りを 1 アンドゥで行う（普通の編集として積む）。
    ///
    /// **桁を触ったらルーラーを出す。** 目盛りが見えていないと、いま何桁目に着いたのかも、
    /// 切れ目がどこにあるのかも分からないまま字だけが動くことになる。
    private func replaceForFieldTab(_ range: NSRange, with text: String) {
        if !columnRulerOn { setColumnRulerVisible(true) }
        guard textView.shouldChangeText(in: range, replacementString: text) else { return }
        textView.textStorage?.replaceCharacters(in: range, with: text)
        textView.didChangeText()
        textView.setSelectedRange(NSRange(location: range.location + (text as NSString).length, length: 0))
        textView.scrollRangeToVisible(textView.selectedRange())
        invalidateLineIndex()
        emitState()
    }

    /// 行内の UTF-16 位置 → 表示桁（1 始まり）。
    private static func displayColumn(of utf16Offset: Int, in line: String) -> Int {
        var width = 0
        var consumed = 0
        for ch in line {
            let len = String(ch).utf16.count
            if consumed >= utf16Offset { break }
            consumed += len
            width += TabularFormatter.displayWidth(String(ch))
        }
        return width + 1
    }

    /// 表示桁（1 始まり）→ 行内の UTF-16 位置。行が短ければ行末。
    private static func utf16Offset(ofColumn column: Int, in line: String) -> Int {
        var width = 1
        var offset = 0
        for ch in line {
            if width >= column { return offset }
            width += TabularFormatter.displayWidth(String(ch))
            offset += String(ch).utf16.count
        }
        return offset
    }

    /// 整形後の表示にガイド線を重ねない。
    ///
    /// **項目定義は「生の本文の桁」**。構造化表示に入ると本文は区切り記号ごと組み直されるので、
    /// 同じ桁に線を引くと項目の切れ目でない所を指す（実機で気づいた）。定義は保ったまま
    /// 描画と操作だけ止め、抜ければそのまま戻る。
    private func updateColumnGuideVisibility() {
        let structured = structuredFormatter != nil || jsonPrettyActive || jsonQueryActive
        textView.columnGuidesHidden = structured
        columnRuler.guidesEditable = !structured
    }

    /// ルーラーへ現在の桁幅・原点・スクロール量・キャレット桁を送る。
    private func syncColumnRuler() {
        guard columnRulerOn else { return }
        let font = textView.font ?? EditorFont.current()
        columnRuler.columnWidth = EditorStyle.columnWidth(for: font)
        // 1 桁目の x は**推測しない**。ガター幅・コンテナ余白・スクロール位置を足し合わせる
        // 式を自分で書くと必ずどれかを二重に数える（実際に行番号ガターぶん右へずれた）。
        // 本文の 1 文字目がどこに描かれているかを AppKit に変換させ、それをそのまま原点にする。
        let offset = scrollView.contentView.bounds.origin.x
        columnRuler.horizontalOffset = offset
        let textOriginInTextView = textView.textContainerOrigin.x
            + (textView.textContainer?.lineFragmentPadding ?? 0)
        let inPane = textView.convert(NSPoint(x: textOriginInTextView, y: 0), to: columnRuler)
        // 変換にはスクロールで流れたぶんが入っている。ルーラー側で改めて引くので足し戻す。
        columnRuler.contentInset = inPane.x + offset
        columnRuler.guides = textView.columnGuides
        let caretColumn = caretPosition.column
        columnRuler.currentColumn = caretColumn
        columnRuler.hint = alignHint()
        // いまどの項目にいるか（Tab で渡ったことがルーラー側でも分かる）。
        // 最後の項目は本文の端で閉じる——開いたままだと帯が画面の端まで伸びる。
        let widest = ColumnRuler.column(atX: (textView.layoutManager?.usedRect(for: textView.textContainer!).width ?? 0),
                                        columnWidth: EditorStyle.columnWidth(for: font))
        columnRuler.currentField = textView.columnGuides.fieldRange(containing: caretColumn,
                                                                    lastColumn: max(widest, caretColumn))
        columnRuler.selectedColumns = selectedColumnRange()
    }

    /// 選択の桁範囲（1 行に収まっているときだけ）。複数行にまたがる選択は桁の帯にならない。
    private func selectedColumnRange() -> ClosedRange<Int>? {
        let range = textView.selectedRange()
        guard range.length > 0 else { return nil }
        let text = textView.string as NSString
        let index = currentLineIndex()
        let start = index.position(at: range.location, in: text)
        let end = index.position(at: NSMaxRange(range), in: text)
        guard start.line == end.line, end.column > start.column else { return nil }
        return start.column...(end.column - 1)
    }

    override var isFlipped: Bool { true }

    deinit { NotificationCenter.default.removeObserver(self) }

    // MARK: - 行頭索引（行番号ガター・キャレット位置の共有キャッシュ）

    /// 表示中の本文の行頭索引。無ければ数え直してキャッシュする。
    private func currentLineIndex() -> LineStartIndex {
        if let cached = lineIndexCache { return cached }
        let index = LineStartIndex(textView.string as NSString)
        lineIndexCache = index
        return index
    }

    /// 本文を差し替えた／編集したときに呼ぶ（次に必要になったとき数え直す）。
    /// 本文が変われば検索の一致位置も無効になるので、ここで数え直す（本文の代入は
    /// delegate を通らないため、textDidChange だけでは取りこぼす）。
    private func invalidateLineIndex() {
        lineIndexCache = nil
        lineNumberRuler?.updateThickness()
        lineNumberRuler?.needsDisplay = true
        if !searchQuery.isEmpty { recomputeMatches() }
    }

    @objc private func scrolled() {
        lineNumberRuler?.needsDisplay = true
        syncColumnRuler()                               // 横スクロールに目盛りを追従させる
        syncStructuredHeader()                          // 列名の帯も一緒に流す
        if !matches.isEmpty { applySearchHighlight() }   // 可視範囲だけ塗るので送り直す
    }

    /// キャレット位置（1 始まりの行・桁）。選択中は選択の先頭を指す。
    private var caretPosition: (line: Int, column: Int) {
        let text = textView.string as NSString
        return currentLineIndex().position(at: textView.selectedRange().location, in: text)
    }

    // MARK: - ファイルを開く

    @discardableResult
    func open(url: URL) -> Bool { open(url: url, forcedEncoding: nil) }

    var currentEncoding: DetectedEncoding { encoding }
    var currentSaveEncoding: DetectedEncoding { encoding }
    var lineEndingName: String { lineEnding.name }
    var totalLineCount: Int { lineCount(of: textView.string) }

    /// 現在のファイルを指定エンコードで開き直す（自動判定ミスの文字化けを直す）。編集は破棄される。
    @discardableResult
    func reopen(withEncoding enc: DetectedEncoding) -> Bool {
        guard let url = fileURL else { return false }
        return open(url: url, forcedEncoding: enc)
    }

    /// `forcedEncoding` を渡すと自動判定を上書きしてそのエンコードでデコードする。
    @discardableResult
    func open(url: URL, forcedEncoding: DetectedEncoding?) -> Bool {
        guard let data = try? Data(contentsOf: url) else {
            NSSound.beep()
            return false
        }
        let prefix = data.prefix(64 * 1024)
        let detected = forcedEncoding ?? EncodingDetector.detect(prefix)
        // 検出エンコードでデコード。失敗時は UTF-8 置換デコードへフォールバック。
        let text: String
        if let s = String(data: data, encoding: detected.stringEncoding) {
            text = s
        } else {
            text = String(decoding: data, as: UTF8.self)
        }
        self.fileURL = url
        self.draftID = nil          // 実ファイルを開いたペインは draft を持たない
        self.userChosenEncoding = forcedEncoding
        self.encoding = detected
        self.lineEnding = LineEnding.detect(Data(prefix), encoding: detected)
        self.byteSize = data.count
        resetStructuredPresentation()
        textView.string = text
        invalidateLineIndex()
        applyParagraphStyle()                       // タブ幅・行間を本文全体へ
        applySyntaxHighlight()
        textView.undoManager?.removeAllActions()   // 読み込みはアンドゥ対象にしない
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        setDirty(false)
        restoreColumnGuides()
        emitState()
        return true
    }

    /// 他のアプリで書き換えられたファイルを取り込み直す。
    /// キャレットとスクロール位置は保つ（自動で走るので、毎回先頭へ飛ばされると使い物にならない）。
    /// エンコードは、ユーザーが「開き直す」で指定していればそれを引き継ぐ（自動判定に戻さない）。
    @discardableResult
    func reloadFromDisk() -> Bool {
        guard let url = fileURL else { return false }
        let selection = textView.selectedRange()
        let scrollOrigin = scrollView.contentView.bounds.origin
        guard open(url: url, forcedEncoding: userChosenEncoding) else { return false }

        // 短くなっていることがあるので、選択は新しい本文の長さへ丸める。
        let length = (textView.string as NSString).length
        let location = min(selection.location, length)
        textView.setSelectedRange(NSRange(location: location,
                                          length: min(selection.length, length - location)))
        scrollView.contentView.scroll(to: scrollOrigin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        return true
    }

    /// セッション復元用の本文（構造化中は元の論理本文）。保存済み・未保存を問わず現在の中身。
    var restorableText: String? { logicalText }

    // MARK: - 印刷（プリントダイアログの「PDF ▸ PDF として保存」で PDF 出力も兼ねる）

    var canPrint: Bool { true }

    /// 表示中の本文を印刷する。改ページ・行の分割は NSTextView に委ねる。
    /// 構造化表示中は整形後の見た目をそのまま刷る（画面と一致させる）。
    func printDocument() {
        let info = NSPrintInfo.shared
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        // ヘッダ/フッタの余白ぶんを確保しつつ、行が切れないよう幅は用紙に合わせる。
        info.topMargin = 36; info.bottomMargin = 36
        info.leftMargin = 36; info.rightMargin = 36

        let op = NSPrintOperation(view: textView, printInfo: info)
        op.jobTitle = fileURL?.lastPathComponent ?? L("doc.untitled")
        op.showsPrintPanel = true
        op.showsProgressPanel = true
        if let win = window {
            op.runModal(for: win, delegate: nil, didRun: nil, contextInfo: nil)
        } else {
            op.run()
        }
    }

    // MARK: - draft（未保存の本文）の読み書き

    /// 打鍵から少し待って draft を書く（連続入力のたびにディスクを叩かない）。
    private func scheduleDraftSave() {
        guard fileURL == nil, draftID != nil else { return }   // 保存済みファイルは draft を持たない
        draftSaveTimer?.invalidate()
        draftSaveTimer = Timer.scheduledTimer(withTimeInterval: Self.draftDebounce, repeats: false) { [weak self] _ in
            self?.flushDraft()
        }
    }

    /// 溜めている本文を今すぐ draft へ書き出す（終了直前・非アクティブ化時にも呼ばれる）。
    func flushDraft() {
        draftSaveTimer?.invalidate()
        draftSaveTimer = nil
        guard fileURL == nil, let id = draftID else { return }
        draftStore.write(id: id, text: logicalText)
    }

    /// draft を捨てる。**ユーザーがドキュメントを閉じた（破棄した）ときだけ呼ぶ。**
    /// 保存済みファイルのペインでは何も起きない（draftID が無い）。
    func discardDraft() {
        draftSaveTimer?.invalidate()
        draftSaveTimer = nil
        guard let id = draftID else { return }
        draftStore.discard(id)
        draftID = nil
    }

    /// draft から未保存の新規ドキュメントを復元する（本文はディスクの draft ファイルが持つ）。
    func restoreDraft(id: String, text: String, dirty: Bool) {
        draftID = id
        restoreUntitled(text: text, dirty: dirty)
    }

    /// 前回終了時の未保存の新規ドキュメントを本文つきで復元する（パスは未確定のまま）。
    func restoreUntitled(text: String, dirty: Bool) {
        fileURL = nil
        encoding = .utf8
        lineEnding = .lf
        byteSize = text.utf8.count
        resetStructuredPresentation()
        textView.string = text
        invalidateLineIndex()
        applyParagraphStyle()
        applySyntaxHighlight()
        textView.undoManager?.removeAllActions()   // 復元はアンドゥ対象にしない
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        lastAutoTitle = autoTitle
        setDirty(dirty)
        emitState()
    }

    /// 空の新規ドキュメントとして初期化する（パス未確定。保存時に確定する）。
    /// この時点で draft の id を振る（本文が空のうちはファイルを作らない）。
    func newDocument() {
        draftID = DraftStore.newID()
        fileURL = nil
        encoding = .utf8
        lineEnding = .lf
        byteSize = 0
        resetStructuredPresentation()
        textView.string = ""
        invalidateLineIndex()
        applySyntaxHighlight()
        textView.undoManager?.removeAllActions()
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        setDirty(false)
        emitState()
    }

    // MARK: - 保存

    /// 変更状態を更新し、変化があれば通知する。
    private func setDirty(_ value: Bool) {
        guard value != isDirty else { return }
        isDirty = value
        onDirtyChange?(value)
    }

    /// 保存時のエンコードを設定する（まだ書き出さない。dirty にして次の保存で反映）。
    /// 小ファイルは文字列を保持しているため、保存エンコード＝バッファのエンコードで区別は不要。
    func setSaveEncoding(_ enc: DetectedEncoding) {
        guard enc != encoding else { return }
        encoding = enc          // ⌘S で write() がこのエンコードへ再符号化して書き出す
        setDirty(true)
        emitState()
    }

    /// 既存パスへ保存（パスが無ければ saveAs）。成功で true。
    @discardableResult
    func save() -> Bool {
        guard let url = fileURL else { return saveAs() }
        return write(to: url)
    }

    /// 保存先を選んで保存（NSSavePanel）。成功で true。
    @discardableResult
    func saveAs() -> Bool {
        let panel = NSSavePanel()
        if let url = fileURL {
            panel.directoryURL = url.deletingLastPathComponent()
            panel.nameFieldStringValue = url.lastPathComponent
        }
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        return write(to: url)
    }

    /// 保存・行数計算に使う論理テキスト。構造化表示中は整形後の見た目ではなく元の本文を返す
    /// （整形は表示だけの変換であり、CSV/JSON の中身を壊さないため）。
    private var logicalText: String { preFilterText ?? preStructuredText ?? textView.string }

    /// 現在のテキストを検出エンコードで原子的に書き出す。
    /// 検出エンコードで表現できない文字が増えていれば UTF-8 にフォールバックする。
    private func write(to url: URL) -> Bool {
        // NSTextView は改行を LF で挿入するため、保存時に全文をファイルの EOL へ揃える。
        let s = lineEnding.normalize(logicalText)
        var enc = encoding
        var data = s.data(using: enc.stringEncoding)
        if data == nil {
            let original = enc.displayName
            enc = .utf8
            data = s.data(using: .utf8)
            let a = NSAlert()
            a.messageText = L("save.encodingFallback", original)
            a.runModal()
        }
        guard let data else { NSSound.beep(); return false }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            NSAlert(error: error).runModal()
            return false
        }
        encoding = enc
        fileURL = url
        byteSize = data.count
        setDirty(false)
        // 本文が実ファイルになった。draft はもう要らない（消してよい 2 経路のうちの 1 つ）。
        discardDraft()
        emitState()
        return true
    }

    // MARK: - NSTextViewDelegate

    /// このペイン専用のアンドゥ。既定では窓のアンドゥを共有するが、1 窓に複数ドキュメントが
    /// 並ぶ作りなので、それでは ⌘Z が別ドキュメントの編集まで巻き戻してしまう。
    func undoManager(for view: NSTextView) -> UndoManager? { paneUndoManager }

    func textDidChange(_ notification: Notification) {
        setDirty(true)
        notifyTitleIfChanged()   // 先頭行が変わったら、タブ名（サイドバー・タイトルバー）を追従させる
        scheduleDraftSave()   // 落ちても直前まで残るよう、未保存の本文をディスクへ
        invalidateLineIndex() // 行がずれた＝行番号ガターとキャレット位置を数え直す
        applySyntaxHighlight()
        emitState()           // 行数・状態を更新
    }

    /// キャレット移動でステータスバーの「行:桁」を更新する。
    func textViewDidChangeSelection(_ notification: Notification) {
        emitState()
    }

    // MARK: - 編集ツールボックス（選択の取得・置換。変換/パイプはこの2つに載る）

    var selectedText: String? {
        guard canEdit else { return nil }
        let range = textView.selectedRange()
        guard range.length > 0 else { return nil }
        return (textView.string as NSString).substring(with: range)
    }

    /// 選択を置換し、NSTextView のアンドゥ機構に載せる（置換後を選択したまま残す）。
    func replaceSelection(with text: String) {
        guard canEdit else { NSSound.beep(); return }
        let range = textView.selectedRange()
        guard range.length > 0 else { NSSound.beep(); return }
        guard textView.shouldChangeText(in: range, replacementString: text) else { return }
        textView.replaceCharacters(in: range, with: text)
        textView.didChangeText()   // textDidChange 経由で dirty/draft/状態が更新される
        textView.setSelectedRange(NSRange(location: range.location, length: (text as NSString).length))
    }

    // MARK: - マルチカーソル（NSTextView の不連続選択に載る＝このペインだけ）

    var supportsMultiCursor: Bool { canEdit }
    func addCaret(above: Bool) {
        guard canEdit else { NSSound.beep(); return }
        textView.addCaret(above: above)
    }
    func selectNextOccurrence() {
        guard canEdit else { NSSound.beep(); return }
        textView.selectNextOccurrence()
    }

    // MARK: - 検索・置換

    func setSearchQuery(_ q: String) {
        guard q != searchQuery else { return }
        searchQuery = q
        rebuildSearch()
    }
    func setCaseSensitive(_ on: Bool) {
        guard on != searchCaseSensitive else { return }
        searchCaseSensitive = on
        rebuildSearch()
    }
    func setRegexMode(_ on: Bool) {
        guard on != searchRegexMode else { return }
        searchRegexMode = on
        rebuildSearch()
    }
    func setPreserveCase(_ on: Bool) { searchPreserveCase = on }
    /// 一致行だけを表示する（live grep）。ON の間は読み取り専用で、本文は一致行だけに差し替わる。
    /// 元の本文は `preFilterText` に退避してあり、保存・行数・draft は常にそちらを見る。
    func setFilterMode(_ on: Bool) {
        guard on != (preFilterText != nil) else { return }
        if on {
            guard supportsSearchFilter else { NSSound.beep(); return }
            preFilterText = textView.string
            textView.isEditable = false
            applyFilteredText()
        } else {
            guard let original = preFilterText else { return }
            preFilterText = nil
            filterLineNumbers = []
            filterMatchedLineNumbers = []
            lineNumberRuler?.displayLineNumber = nil
            lineNumberRuler?.maxLineNumberOverride = nil
            textView.isEditable = true
            textView.delegate = nil
            textView.string = original
            textView.delegate = self
            applyParagraphStyle(); applyColors()
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            invalidateLineIndex()
            recomputeMatches()
            emitState()
        }
    }

    var filterContextLines: Int {
        AppSettings.filterContextLines
    }

    /// 一致行の前後に足す行数を変える。絞り込み中なら本文を載せ直す。
    func setFilterContextLines(_ n: Int) {
        let clamped = min(max(0, n), FilterContext.maxContext)
        let changed = clamped != contextLines
        contextLines = clamped
        AppSettings.filterContextLines = clamped
        guard changed else { return }
        // 時間帯で絞っている最中は載せ直さない（載せ直すと検索由来の絞り込みに化ける）。
        if preFilterText != nil, !filterIsExplicit { applyFilteredText() }
    }

    @objc private func filterContextChanged(_ notification: Notification) {
        let current = AppSettings.filterContextLines
        guard current != contextLines else { return }
        contextLines = current
        if preFilterText != nil, !filterIsExplicit { applyFilteredText() }
    }

    /// 指定した行だけを表示する（時間分布のドラッグ選択から）。空配列なら解除。
    func showOnlyLines(_ lines: [Int]) {
        guard !lines.isEmpty else {
            if preFilterText != nil { setFilterMode(false) }
            return
        }
        guard supportsSearchFilter else { NSSound.beep(); return }
        if preFilterText == nil {
            preFilterText = textView.string
            textView.isEditable = false
        }
        applyFilteredText(only: Set(lines))
    }

    /// 元の本文から一致行だけを抜き出して表示に載せ直す。クエリを変えるたびに呼ぶ。
    /// クエリが空なら一致は 0 件＝何も出ない（巨大ファイル側のフィルタと同じ振る舞い）。
    ///
    /// 前後 N 行の設定があれば、一致行の周りの行も一緒に載せる（`grep -C` 相当）。
    /// **時間帯を指定された絞り込み（`explicit`）には足さない**——選んだ範囲の外の行が
    /// 混ざると「選んだ時間帯」が嘘になる。
    private func applyFilteredText(only explicit: Set<Int>? = nil) {
        guard let source = preFilterText else { return }
        var lines = source.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }   // 末尾改行の余り（幻の空行を作らない）
        var matched: [Int] = []
        for (i, line) in lines.enumerated() {
            // 行を指定されていればそれに従う（時間分布からの絞り込み）。無ければ検索の一致行。
            let keep = explicit.map { $0.contains(i) } ?? !matchRanges(in: line).isEmpty
            if keep { matched.append(i) }
        }
        let numbers = explicit == nil
            ? FilterContext.expand(matches: matched, context: contextLines, lineCount: lines.count)
            : matched
        let kept = numbers.map { lines[$0] }
        filterIsExplicit = explicit != nil
        filterMatchedLineNumbers = matched
        filterLineNumbers = numbers
        // ガターは表示順ではなく**元の行番号**を出す（飛び飛びであることが分かるように）。
        lineNumberRuler?.displayLineNumber = { [weak self] row in
            guard let self, row >= 0, row < self.filterLineNumbers.count else { return row + 1 }
            return self.filterLineNumbers[row] + 1
        }
        lineNumberRuler?.maxLineNumberOverride = max(lines.count, 1)

        textView.delegate = nil
        textView.string = kept.isEmpty ? "" : kept.joined(separator: "\n") + "\n"
        textView.delegate = self
        applyParagraphStyle(); applyColors()
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        lineIndexCache = nil
        lineNumberRuler?.updateThickness()
        lineNumberRuler?.needsDisplay = true
        recomputeMatches()
        emitState()
    }

    /// クエリ・モードからパターンを組み直し、一致を数え直す。
    private func rebuildSearch() {
        searchTerms = []
        searchRegex = nil
        searchInvalid = false
        if !searchQuery.isEmpty {
            if searchRegexMode {
                // ^ / $ は行頭・行末に当てる（巨大ファイル側が行ごとに照合するのと同じ手触り）。
                var opts: NSRegularExpression.Options = [.anchorsMatchLines]
                if !searchCaseSensitive { opts.insert(.caseInsensitive) }
                do { searchRegex = try NSRegularExpression(pattern: searchQuery, options: opts) }
                catch { searchInvalid = true }
            } else {
                searchTerms = SearchMode.splitTerms(searchQuery)
            }
        }
        // 一致行だけ表示の最中は、載せている本文そのものを作り直す（中で数え直しまでやる）。
        if preFilterText != nil { applyFilteredText() } else { recomputeMatches() }
    }

    /// 本文全体の一致を数え直し、ハイライトと件数表示を更新する。
    private func recomputeMatches() {
        matches = matchRanges(in: textView.string)
        matchesCapped = matches.count >= Self.matchCap
        currentMatch = 0
        applySearchHighlight()
        emitSearchState()
    }

    /// 文字列中の一致（UTF-16 レンジ・本文順）。リテラルは語ごとの出現をすべて拾う。
    private func matchRanges(in text: String) -> [NSRange] {
        guard !searchInvalid else { return [] }
        let ns = text as NSString
        var out: [NSRange] = []
        if let rx = searchRegex {
            rx.enumerateMatches(in: text, range: NSRange(location: 0, length: ns.length)) { m, _, stop in
                if let r = m?.range, r.length > 0 {
                    out.append(r)
                    if out.count >= Self.matchCap { stop.pointee = true }
                }
            }
            return out
        }
        let opts: NSString.CompareOptions = searchCaseSensitive ? [] : .caseInsensitive
        for term in searchTerms where !term.isEmpty {
            var from = 0
            while from <= ns.length, out.count < Self.matchCap {
                let r = ns.range(of: term, options: opts, range: NSRange(location: from, length: ns.length - from))
                if r.location == NSNotFound { break }
                out.append(r)
                from = r.location + max(1, r.length)
            }
        }
        if searchTerms.count > 1 { out.sort { $0.location < $1.location } }
        return out
    }

    private func emitSearchState() {
        onSearchState?(currentMatch, matches.count, false, 0, searchInvalid, matchesCapped)
    }

    /// 一致を塗る。可視範囲だけ塗るのでヒットが数万でもスクロールが重くならない
    /// （本文の属性ではなく temporary attribute＝アンドゥにも保存にも乗らない）。
    private func applySearchHighlight() {
        guard let lm = textView.layoutManager else { return }
        let full = NSRange(location: 0, length: (textView.string as NSString).length)
        lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: full)
        guard !matches.isEmpty else { return }
        // 「現在の一致」は選択（NSTextView が上から描く）で示す。ここは全一致を同じ色で塗る。
        let color = EditorTheme.current().searchMatch
        let visible = visibleCharacterRange()
        for r in matches where NSIntersectionRange(r, visible).length > 0 {
            lm.addTemporaryAttributes([.backgroundColor: color], forCharacterRange: r)
        }
    }

    /// いま画面に出ている文字範囲（前後に少し余裕を持たせる）。
    private func visibleCharacterRange() -> NSRange {
        guard let lm = textView.layoutManager, let container = textView.textContainer else {
            return NSRange(location: 0, length: 0)
        }
        let glyphs = lm.glyphRange(forBoundingRect: textView.visibleRect, in: container)
        let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let length = (textView.string as NSString).length
        let start = max(0, chars.location - 1000)
        let end = min(length, chars.location + chars.length + 1000)
        return NSRange(location: start, length: max(0, end - start))
    }

    func findNext() {
        guard !matches.isEmpty else { NSSound.beep(); return }
        let sel = textView.selectedRange()
        let from = sel.location + sel.length
        // 選択の後ろにある最初の一致。無ければ先頭へ回り込む。
        let idx = matches.firstIndex { $0.location >= from } ?? 0
        select(match: idx)
    }

    func findPrev() {
        guard !matches.isEmpty else { NSSound.beep(); return }
        let sel = textView.selectedRange()
        let idx = matches.lastIndex { $0.location < sel.location } ?? (matches.count - 1)
        select(match: idx)
    }

    /// `index` 番目の一致を選択して画面に入れる。
    private func select(match index: Int) {
        guard index >= 0, index < matches.count else { return }
        currentMatch = index + 1
        let r = matches[index]
        textView.setSelectedRange(r)
        textView.scrollRangeToVisible(r)
        applySearchHighlight()
        emitSearchState()
    }

    /// 現在の一致を置換して次へ。選択が一致でなければ次を探すだけ（＝押し続けで送れる）。
    func replaceCurrent(with replacement: String) {
        guard canEdit else { NSSound.beep(); return }
        guard !matches.isEmpty else { NSSound.beep(); return }
        let sel = textView.selectedRange()
        guard sel.length > 0, matches.contains(where: { NSEqualRanges($0, sel) }),
              let text = replacementText(for: sel, with: replacement) else {
            findNext()
            return
        }
        guard textView.shouldChangeText(in: sel, replacementString: text) else { return }
        textView.replaceCharacters(in: sel, with: text)
        textView.didChangeText()   // textDidChange 経由で dirty/draft/一致の数え直しが走る
        let after = NSRange(location: sel.location + (text as NSString).length, length: 0)
        textView.setSelectedRange(after)
        findNext()
    }

    /// 一致をすべて置換（1 アンドゥ）。
    func replaceAll(with replacement: String) {
        guard canEdit, !matches.isEmpty, let storage = textView.textStorage else { NSSound.beep(); return }
        var ranges: [NSRange] = []
        var strings: [String] = []
        var last = -1
        for r in matches {
            guard r.location >= last else { continue }   // 語が重なった一致は先に採った方を優先
            guard let s = replacementText(for: r, with: replacement) else { continue }
            ranges.append(r)
            strings.append(s)
            last = r.location + r.length
        }
        guard !ranges.isEmpty else { NSSound.beep(); return }
        guard textView.shouldChangeText(inRanges: ranges.map { NSValue(range: $0) },
                                        replacementStrings: strings) else { return }
        // 後ろから当てる（前を先に置換すると後ろのレンジがずれる）。
        storage.beginEditing()
        for (r, s) in zip(ranges, strings).reversed() { storage.replaceCharacters(in: r, with: s) }
        storage.endEditing()
        textView.didChangeText()
        applyParagraphStyle()   // 挿入分にもタブ幅・行間を効かせる
        textView.setSelectedRange(NSRange(location: min(ranges[0].location, storage.length), length: 0))
    }

    /// 一致レンジ `range` に当てる置換後文字列（正規表現は $1 展開・ケース維持を反映）。
    /// パターンに一致しなくなっていれば nil。
    private func replacementText(for range: NSRange, with replacement: String) -> String? {
        let ns = textView.string as NSString
        guard range.location >= 0, NSMaxRange(range) <= ns.length else { return nil }
        let matched = ns.substring(with: range)
        func shaped(_ s: String) -> String {
            searchPreserveCase ? CasePreserving.apply(s, matching: matched) : s
        }
        if let rx = searchRegex {
            let text = textView.string
            guard let m = rx.firstMatch(in: text, range: range), NSEqualRanges(m.range, range) else { return nil }
            return shaped(rx.replacementString(for: m, in: text, offset: 0, template: replacement))
        }
        return shaped(replacement)
    }

    /// 行ジャンプ（1 始まり）。その行の先頭へキャレットを置いて画面に入れる。
    // MARK: - しおり

    private(set) var bookmarks: Set<Int> = []
    var bookmarkedLines: Set<Int> { bookmarks }

    /// キャレットのある行（0 始まり）。
    private var caretLine0: Int {
        let index = currentLineIndex()
        return index.lineIndex(at: textView.selectedRange().location)
    }

    /// 表示行（0 始まり）を元ファイルの行へ。絞り込み中は表示と元の行番号がずれる。
    private func absoluteLine(forRow row: Int) -> Int {
        preFilterText != nil && row >= 0 && row < filterLineNumbers.count ? filterLineNumbers[row] : row
    }

    func toggleBookmark() { toggleBookmark(line: absoluteLine(forRow: caretLine0)) }

    /// 元ファイルの行（0 始まり）のしおりを付け外しする。
    func toggleBookmark(line: Int) {
        if bookmarks.contains(line) { bookmarks.remove(line) } else { bookmarks.insert(line) }
        // 行番号ルーラーに印を描き直させる（小ファイル側のガターはこちら）。
        lineNumberRuler?.bookmarkedLines = bookmarks
        lineNumberRuler?.needsDisplay = true
        NotificationCenter.default.post(name: .bookmarksChanged, object: self)
    }

    /// しおりだけ表示の元になる行（昇順・元ファイルの行）。表示中だけ非 nil。
    private var bookmarkViewLines: [Int]?
    var isBookmarkView: Bool { bookmarkViewLines != nil }

    @discardableResult
    func setBookmarkView(_ on: Bool) -> Bool {
        if on {
            guard !bookmarks.isEmpty, supportsSearchFilter else { NSSound.beep(); return false }
            let lines = bookmarks.sorted()
            bookmarkViewLines = lines
            showOnlyLines(lines)
            return true
        }
        guard bookmarkViewLines != nil else { return true }
        bookmarkViewLines = nil
        showOnlyLines([])
        return true
    }

    /// ガターのクリック（`row` は表示行）。1 回＝付け外し（しおりだけ表示中も行は残す）。
    /// しおりだけ表示中のダブルクリック＝しおりを外して行も表示から消す。
    private func gutterClicked(row: Int, clickCount: Int) {
        let line = absoluteLine(forRow: row)
        guard clickCount >= 2, var lines = bookmarkViewLines else {
            toggleBookmark(line: line)
            return
        }
        bookmarks.remove(line)
        lineNumberRuler?.bookmarkedLines = bookmarks
        lines.removeAll { $0 == line }
        guard !lines.isEmpty else {
            setBookmarkView(false)
            NotificationCenter.default.post(name: .bookmarkViewEnded, object: self)
            return
        }
        let keepY = scrollView.contentView.bounds.origin.y
        bookmarkViewLines = lines
        showOnlyLines(lines)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: keepY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        lineNumberRuler?.needsDisplay = true
    }

    func goToBookmark(forward: Bool) {
        let from = absoluteLine(forRow: caretLine0)
        let target = forward ? bookmarks.filter { $0 > from }.min()
                             : bookmarks.filter { $0 < from }.max()
        guard let target else { NSSound.beep(); return }
        if preFilterText != nil {
            // 絞り込み中は本文に出ている行だけが行き先になる。
            guard let row = filterLineNumbers.firstIndex(of: target) else { NSSound.beep(); return }
            goToLine(row + 1)
        } else {
            goToLine(target + 1)
        }
    }

    func goToLine(_ line1Based: Int) {
        let ns = textView.string as NSString
        guard ns.length >= 0 else { return }
        let index = currentLineIndex()
        let line0 = min(max(0, line1Based - 1), max(0, index.lineCount - 1))
        let location = min(index.start(ofLine: line0), ns.length)
        let range = NSRange(location: location, length: 0)
        textView.setSelectedRange(range)
        textView.scrollRangeToVisible(range)
        focusContent()
    }

    private func lineRange(_ line1Based: Int) -> NSRange? {
        let ns = textView.string as NSString
        guard ns.length > 0 else { return nil }
        let index = currentLineIndex()
        let line0 = line1Based - 1
        guard line0 >= 0, line0 < index.lineCount else { return nil }
        let start = index.start(ofLine: line0)
        let end = (line0 + 1 < index.lineCount) ? index.start(ofLine: line0 + 1) : ns.length
        var contentEnd = end
        if contentEnd > start, ns.character(at: contentEnd - 1) == 0x0A {
            contentEnd -= 1
            if contentEnd > start, ns.character(at: contentEnd - 1) == 0x0D {
                contentEnd -= 1
            }
        }
        return NSRange(location: start, length: max(0, contentEnd - start))
    }

    func lineText(_ line1Based: Int) -> String? {
        let text = logicalText
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        let line0 = line1Based - 1
        guard line0 >= 0, line0 < lines.count else { return nil }
        return lines[line0]
    }

    func replaceLine(_ line1Based: Int, with newText: String) -> Bool {
        if let original = preStructuredText {
            // 構造化表示中: 元の生テキストを置換し、構造化表示を再描画して保存
            var lines = original.components(separatedBy: "\n")
            let hasTrailingNewline = lines.last == ""
            if hasTrailingNewline { lines.removeLast() }
            let line0 = line1Based - 1
            guard line0 >= 0, line0 < lines.count else { return false }
            lines[line0] = newText
            var updated = lines.joined(separator: "\n")
            if hasTrailingNewline { updated += "\n" }
            preStructuredText = updated
            // 構造化フォーマッタを再構築して再描画
            if let mode = structuredMode {
                let sample = lines.count > 2000
                    ? Array(lines.prefix(1000)) + Array(lines.suffix(1000))
                    : lines
                structuredFormatter = TabularFormatter.build(mode: mode, sampleLines: sample, fields: [])
            }
            renderStructured()
            if let url = fileURL {
                if write(to: url) {
                    onSaveCompleted?()
                }
            } else {
                isDirty = true
                onDirtyChange?(true)
            }
            return true
        }

        guard let range = lineRange(line1Based) else { return false }
        textView.replaceCharacters(in: range, with: newText)
        if let url = fileURL {
            if write(to: url) {
                onSaveCompleted?()
            }
        }
        return true
    }

    // MARK: - DocumentPane

    func reEmitState() { emitState() }

    func focusContent() {
        window?.makeFirstResponder(textView)
    }

    /// 非表示中に本文を差し込んだペインをアクティブ表示にした直後、確実に描画させる。
    /// 隠れたまま `string` を設定するとグリフのレイアウトが遅延し、操作するまで空に
    /// 見えることがある。フレーム確定→グリフレイアウト→再描画を明示的に走らせる。
    func ensureVisibleLayout() {
        layoutSubtreeIfNeeded()
        if let container = textView.textContainer, let lm = textView.layoutManager {
            lm.ensureLayout(for: container)
        }
        textView.needsDisplay = true
    }

    func applyCurrentFontSize() {
        textView.font = EditorFont.current()
        applyParagraphStyle()   // 行高はフォント依存なので再計算する
        applySyntaxHighlight()   // bold/italic のフォントも新しいサイズで作り直す
        lineNumberRuler?.updateThickness()   // 行番号も同じフォントで描くので幅が変わる
        lineNumberRuler?.needsDisplay = true
    }

    func applyDisplaySettings() {
        textView.cursorShape = AppSettings.cursorShape
        textView.highlightCurrentLine = AppSettings.highlightCurrentLine
        textView.showInvisibles = AppSettings.showInvisibles
        applyParagraphStyle()   // タブ幅・行間
        applyColors()           // 配色（テーマ）
        applySyntaxHighlight()   // アクセント色もテーマ依存なので塗り直す
        scrollView.rulersVisible = AppSettings.showLineNumbers
        lineNumberRuler?.updateThickness()
        lineNumberRuler?.needsDisplay = true
        textView.needsDisplay = true
    }

    // MARK: - 構造化表示

    func setStructuredMode(_ mode: StructuredMode?) {
        applyStructuredMode(mode)
        updateColumnGuideVisibility()   // 整形後の表示にガイド線を残さない（入口が多いのでここで一括）
        updateTopLayout()               // 構造化中は列名の帯へ張り替える
        syncStructuredHeader()
    }

    private func applyStructuredMode(_ mode: StructuredMode?) {
        if jsonQueryActive { closeJsonQuery() }   // クエリ中に構造化へ切替えるならまず畳む
        guard let mode else {
            // OFF: 本文復元・編集可・折り返し復帰。
            cancelLineEditing()
            let targetLine = currentLineIndex().lineIndex(at: textView.selectedRange().location) + 1
            mismatchedLineNumbers = []
            lastMismatchJumpIndex = -1
            onColumnMismatchChange?(0)
            let original = preStructuredText ?? textView.string
            structuredFormatter = nil
            jsonPrettyActive = false
            preStructuredText = nil
            textView.isEditable = true
            setWrapMode(wrapped: true)
            textView.delegate = nil
            textView.string = original
            // `NSTextStorage.replaceCharacters(in:with:)` は置き換える範囲の**先頭文字の属性**を
            // 新しい文字列へ引き継ぐ。CSV/TSV の構造化表示は 1 行目を太字にしているので、
            // 直前まで太字だった 1 文字目から続けて置き換えると、戻した本文が丸ごと太字になる
            // （実機で踏んだ・2026-09-25）。`applyCurrentFontSize()` と同じやり方で全体を通常の
            // フォントへ揃え直す。
            textView.font = EditorFont.current()
            textView.delegate = self
            applyParagraphStyle(); applyColors()
            invalidateLineIndex()
            goToLine(targetLine)
            applySyntaxHighlight()
            emitState()
            return
        }
        // ON: 現在の本文から整形（読み取り専用）。
        // フィルタ中なら先に畳む。小ファイルは**本文そのもの**を整形後のテキストへ
        // 差し替えるので、絞り込んだ本文の上に整形を重ねられない。重ねると、あとから
        // 走るフィルタ解除（`hideSearch` → `setFilterMode(false)`）が元の全文で本文を
        // 上書きし、整形結果だけが消えて列名の帯と行数だけが残っていた（2026-08-21）。
        if preFilterText != nil { setFilterMode(false) }
        let source = preStructuredText ?? textView.string
        // JSON 整形は単一ドキュメントの字下げ（列指向でない）。不正 JSON なら切り替えず beep。
        if mode == .json {
            guard let pretty = JsonFormatter.pretty(source) else { NSSound.beep(); return }
            preStructuredText = source
            structuredFormatter = nil
            jsonPrettyActive = true
            textView.isEditable = false
            setWrapMode(wrapped: false)
            textView.delegate = nil
            textView.textStorage?.setAttributedString(readonlyAttributed(pretty))
            textView.delegate = self
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            invalidateLineIndex()
            return
        }
        var lines = source.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }   // 末尾改行の余り
        // 先頭だけでは後半で桁が伸びる列を取りこぼすため、両端をサンプルする
        // （大ファイル側の `structuredSampleLines` と同じ方針）。
        let sample = lines.count > 2000
            ? Array(lines.prefix(1000)) + Array(lines.suffix(1000))
            : lines
        // 固定長は中身から列を割り出せない。桁ガイド（＝人間が置いた切れ目）が定義そのもの。
        var fields: [ClosedRange<Int>] = []
        if mode == .fixedWidth {
            guard textView.columnGuides.hasFieldBoundaries else { NSSound.beep(); return }
            fields = textView.columnGuides.fieldRanges(fitting: sample)
            guard !fields.isEmpty else { NSSound.beep(); return }
        }
        preStructuredText = source
        jsonPrettyActive = false
        structuredFormatter = TabularFormatter.build(mode: mode, sampleLines: sample, fields: fields)
        textView.isEditable = false
        setWrapMode(wrapped: false)
        renderStructured()
    }

    /// いまの整形器で本文を組み直す。**列幅を変えたときはここだけを呼ぶ**
    /// （`setStructuredMode` を通すと列幅がサンプルから再計算され、変えた幅が消える）。
    private func renderStructured() {
        guard let fmt = structuredFormatter, let source = preStructuredText else { return }
        var lines = source.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        let formatted = formattedText(lines: lines, formatter: fmt)
        let selection = textView.selectedRange()
        textView.delegate = nil
        textView.textStorage?.setAttributedString(formatted)
        textView.delegate = self
        let length = (textView.string as NSString).length
        textView.setSelectedRange(NSRange(location: min(selection.location, length), length: 0))
        invalidateLineIndex()
        syncStructuredHeader()
    }

    /// 列幅をドラッグで変えた（ヘッダ帯から呼ばれる）。
    private func resizeStructuredColumn(_ index: Int, to width: Int) {
        guard let fmt = structuredFormatter else { return }
        structuredFormatter = fmt.withColumnWidth(index, width)
        renderStructured()
    }

    /// 列をドラッグで並べ替えた（ヘッダ帯から呼ばれる。B19）。
    private func reorderStructuredColumn(_ from: Int, _ to: Int) {
        guard let fmt = structuredFormatter else { return }
        structuredFormatter = fmt.movingColumn(from, to: to)
        renderStructured()
    }

    /// 整形済みの読み取り専用テキスト（等幅・CSV/TSV は先頭行を太字、列数不一致行は薄赤ハイライト）。
    private func formattedText(lines: [String], formatter: TabularFormatter) -> NSAttributedString {
        let font = EditorFont.current()
        let theme = EditorTheme.current()
        let style = EditorStyle.paragraphStyle(for: font)
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: theme.foreground, .paragraphStyle: style]
        let bold = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        let out = NSMutableAttributedString()

        var mismatches: [Int] = []
        let sep: Character? = (formatter.mode == .csv) ? "," : (formatter.mode == .tsv ? "\t" : nil)
        let isDelimited = sep != nil
        var expectedCount = 0
        if isDelimited, let first = lines.first {
            expectedCount = TabularFormatter.splitDelimited(first, sep: sep!, csvQuotes: formatter.mode == .csv).count
        }

        for (i, line) in lines.enumerated() {
            var attrs = base
            // 先頭行が列名なのは CSV/TSV だけ（NDJSON はキー投影、固定長は見出しが無い）。
            if formatter.mode == .csv || formatter.mode == .tsv, i == 0 {
                attrs[.font] = bold
            } else if isDelimited, expectedCount > 0 {
                let colCount = TabularFormatter.splitDelimited(line, sep: sep!, csvQuotes: formatter.mode == .csv).count
                if colCount != expectedCount {
                    attrs[.backgroundColor] = NSColor.systemRed.withAlphaComponent(0.12)
                    mismatches.append(i + 1) // 1 始まりの行番号
                }
            }
            out.append(NSAttributedString(string: formatter.format(line), attributes: attrs))
            out.append(NSAttributedString(string: "\n", attributes: base))
        }

        self.mismatchedLineNumbers = mismatches
        self.lastMismatchJumpIndex = -1
        self.onColumnMismatchChange?(mismatches.count)

        return out
    }

    /// 読み取り専用の整形テキスト（等幅・テーマ配色）。JSON 整形の描画に使う。
    private func readonlyAttributed(_ s: String) -> NSAttributedString {
        let font = EditorFont.current()
        let theme = EditorTheme.current()
        let style = EditorStyle.paragraphStyle(for: font)
        return NSAttributedString(string: s,
                                  attributes: [.font: font, .foregroundColor: theme.foreground, .paragraphStyle: style])
    }

    // MARK: - JSON その場クエリ（結果は揮発＝保存しない読み取り専用）

    var supportsJsonQuery: Bool { true }
    var jsonQueryIsActive: Bool { jsonQueryActive }

    /// クエリバーを開閉する。開くには本文が妥当な JSON であること（不正なら beep）。
    func toggleJsonQuery() {
        applyToggleJsonQuery()
        updateColumnGuideVisibility()
    }

    private func applyToggleJsonQuery() {
        if jsonQueryActive { closeJsonQuery(); return }
        let source = preStructuredText ?? textView.string
        guard JsonFormatter.pretty(source) != nil else { NSSound.beep(); return }   // 妥当な JSON のみ
        // 構造化/整形が出ていたら畳んでソースを確定。
        preStructuredText = source
        structuredFormatter = nil
        jsonPrettyActive = false
        jsonQueryActive = true
        textView.isEditable = false
        setWrapMode(wrapped: false)
        showQueryBar(true)
        jsonQueryBar.clear()
        runJsonQuery("")                 // 空＝全体を整形表示
        jsonQueryBar.focusField()
    }

    /// 式を評価して結果で本文を置き換える。空式は全体整形。エラーはバーに赤字表示。
    private func runJsonQuery(_ expr: String) {
        guard jsonQueryActive, let source = preStructuredText else { return }
        do {
            let text = try JsonQuery.run(expr, onJSONText: source)
            textView.delegate = nil
            textView.textStorage?.setAttributedString(readonlyAttributed(text))
            textView.delegate = self
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            invalidateLineIndex()
            jsonQueryBar.setStatus(error: nil)
        } catch {
            jsonQueryBar.setStatus(error: L("jsonquery.error"))
        }
    }

    /// クエリを終了して元の本文・編集可へ戻す（結果は保存しない）。
    private func closeJsonQuery() {
        guard jsonQueryActive else { return }
        jsonQueryActive = false
        showQueryBar(false)
        jsonQueryBar.clear()
        guard let original = preStructuredText else { textView.isEditable = true; return }
        preStructuredText = nil
        textView.isEditable = true
        setWrapMode(wrapped: true)
        textView.delegate = nil
        textView.string = original
        textView.delegate = self
        applyParagraphStyle(); applyColors()
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        invalidateLineIndex()
        emitState()
    }

    private func showQueryBar(_ show: Bool) {
        jsonQueryBar.isHidden = !show
        updateTopLayout()
    }

    /// 折り返し（true）／横スクロール（false・列を折り返さない）を切り替える。
    private func setWrapMode(wrapped: Bool) {
        guard let container = textView.textContainer else { return }
        if wrapped {
            container.widthTracksTextView = true
            textView.isHorizontallyResizable = false
            textView.autoresizingMask = [.width]
            scrollView.hasHorizontalScroller = false
        } else {
            container.widthTracksTextView = false
            let big = CGFloat.greatestFiniteMagnitude
            container.size = NSSize(width: big, height: big)
            textView.isHorizontallyResizable = true
            textView.maxSize = NSSize(width: big, height: big)
            scrollView.hasHorizontalScroller = true
        }
    }

    /// 別ファイル読込・新規時に構造化表示を解除して素の編集状態へ戻す。
    private func resetStructuredPresentation() {
        if jsonQueryActive {
            jsonQueryActive = false
            showQueryBar(false)
            jsonQueryBar.clear()
        }
        guard structuredFormatter != nil || jsonPrettyActive || preStructuredText != nil else { return }
        structuredFormatter = nil
        jsonPrettyActive = false
        preStructuredText = nil
        textView.isEditable = true
        setWrapMode(wrapped: true)
    }

    /// 本文エリアの配色（前景・背景・選択）をテーマから適用する。現在行ハイライトは
    /// `EditorTextView` が描画時に `EditorTheme` を直接読む。
    private func applyColors() {
        let theme = EditorTheme.current()
        let translucent = !EditorTheme.isOpaqueBackground
        textView.textColor = theme.foreground
        textView.backgroundColor = EditorTheme.withBackgroundOpacity(theme.background)
        textView.insertionPointColor = theme.foreground
        // 透明時は背後（窓＝デスクトップ）を透かすため、周りのスクロールビューは背景を描かない。
        textView.drawsBackground = true
        scrollView.drawsBackground = !translucent
        scrollView.backgroundColor = EditorTheme.withBackgroundOpacity(theme.background)
        textView.enclosingScrollView?.contentView.drawsBackground = !translucent
        textView.selectedTextAttributes[.backgroundColor] = theme.selection
    }

    /// 段落スタイル（タブ幅・行間）を typingAttributes と本文全体へ適用する。
    private func applyParagraphStyle() {
        let style = EditorStyle.paragraphStyle(for: textView.font ?? EditorFont.current())
        textView.defaultParagraphStyle = style
        textView.typingAttributes[.paragraphStyle] = style
        if let storage = textView.textStorage, storage.length > 0 {
            storage.addAttribute(.paragraphStyle, value: style,
                                 range: NSRange(location: 0, length: storage.length))
        }
    }

    // MARK: - 構文ハイライト（Markdown・主要なコード言語）

    /// この上限を超える本文では塗らない（打鍵のたびに本文全体を舐め直す方式なので、
    /// 大きすぎるファイルで入力が重くなるのを避ける）。8MB まで開けるこのペインでも、
    /// 実際に手で編集する文書・スクリプトはまずこの範囲に収まる。
    private static let syntaxHighlightSizeLimit = 2 * 1024 * 1024

    private enum EditorLanguage: Equatable { case markdown, code(CodeSyntax.Language) }

    /// 拡張子から判定する。既知の拡張子でなければ nil（＝塗らない）。
    private var currentLanguage: EditorLanguage? {
        guard let ext = fileURL?.pathExtension.lowercased() else { return nil }
        if ext == "md" || ext == "markdown" { return .markdown }
        if let lang = CodeSyntax.Language.detect(extension: ext) { return .code(lang) }
        return nil
    }

    /// 太字・斜体に見せる属性を作る。`NSFontDescriptor` の symbolic traits で判定する
    /// （古い `NSFontManager.convert(_:toHaveTrait:)` は、SF Mono のような San Francisco
    /// 系のフォントで Bold 書体を正しく見つけられないことがある——family/face の持ち方が
    /// 旧来の PostScript フォントと違うため。`NSFontDescriptor` は Core Text 経由でそれも拾える）。
    /// それでも実体が無いフォント（Monaco など）では、負の `strokeWidth`（縁を太らせる）／
    /// `obliqueness`（斜めに倒す）で見た目だけ寄せる。
    private func styledAttributes(baseFont: NSFont, trait: NSFontDescriptor.SymbolicTraits,
                                   color: NSColor) -> [NSAttributedString.Key: Any] {
        var traits = baseFont.fontDescriptor.symbolicTraits
        traits.insert(trait)
        let descriptor = baseFont.fontDescriptor.withSymbolicTraits(traits)
        if let styled = NSFont(descriptor: descriptor, size: baseFont.pointSize),
           styled.fontDescriptor.symbolicTraits.contains(trait) {
            return [.font: styled, .foregroundColor: color]
        }
        var attrs: [NSAttributedString.Key: Any] = [.font: baseFont, .foregroundColor: color]
        if trait == .bold {
            attrs[.strokeWidth] = -3.0
            attrs[.strokeColor] = color
        } else if trait == .italic {
            attrs[.obliqueness] = 0.2
        }
        return attrs
    }

    /// 見出し・強調・コメント・文字列・予約語などを役割ごとに塗り直す。
    /// `NSLayoutManager` の temporary attribute だけを使う（検索ハイライトと同じやり方）ので
    /// textStorage は変えず、undo にも保存にも一切乗らない。
    private func applySyntaxHighlight() {
        guard let lm = textView.layoutManager else { return }
        let text = textView.string as NSString
        let full = NSRange(location: 0, length: text.length)
        let keys: [NSAttributedString.Key] = [.foregroundColor, .font, .underlineStyle, .strikethroughStyle]
        for key in keys { lm.removeTemporaryAttribute(key, forCharacterRange: full) }

        guard let language = currentLanguage, canEdit, full.length <= Self.syntaxHighlightSizeLimit else { return }

        switch language {
        case .markdown:
            let lines = MarkdownSyntax.lineRanges(text)
            let fenced = MarkdownSyntax.fencedLineNumbers(lines.map { text.substring(with: $0) })
            let spans = MarkdownSyntax.spans(text: text, lineRanges: lines, fenced: fenced)
            guard !spans.isEmpty else { return }

            let baseFont = textView.font ?? EditorFont.current()
            // 役割ごとに色相を変える：見出し/リスト＝青（構造）、強調＝オレンジ／紫、コード＝緑、
            // 引用・罫線・パイプ＝グレー（脇役）、リンクは既存の linkColor のまま。
            let headingColor = NSColor.systemBlue
            let boldColor = NSColor.systemOrange
            let italicColor = NSColor.systemPurple
            let codeColor = NSColor.systemGreen
            let quietColor = NSColor.secondaryLabelColor

            for span in spans {
                let attrs: [NSAttributedString.Key: Any]
                switch span.role {
                case .heading:
                    attrs = styledAttributes(baseFont: baseFont, trait: .bold, color: headingColor)
                case .bold:
                    attrs = styledAttributes(baseFont: baseFont, trait: .bold, color: boldColor)
                case .italic:
                    attrs = styledAttributes(baseFont: baseFont, trait: .italic, color: italicColor)
                case .strikethrough:
                    attrs = [.strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: quietColor]
                case .inlineCode:     attrs = [.foregroundColor: codeColor]
                case .codeBlock:      attrs = [.foregroundColor: codeColor]
                case .blockquote:
                    attrs = styledAttributes(baseFont: baseFont, trait: .italic, color: quietColor)
                case .horizontalRule: attrs = [.foregroundColor: quietColor]
                case .listMarker:     attrs = [.foregroundColor: headingColor]
                case .link:           attrs = [.foregroundColor: NSColor.linkColor, .underlineStyle: NSUnderlineStyle.single.rawValue]
                case .tablePipe:      attrs = [.foregroundColor: quietColor]
                }
                lm.addTemporaryAttributes(attrs, forCharacterRange: span.range)
            }

        case .code(let codeLanguage):
            let spans = CodeSyntax.spans(text: text, language: codeLanguage)
            guard !spans.isEmpty else { return }
            // コードは役割ごとに色相を変える（キーワード＝青、文字列＝赤、数値＝青緑、コメント＝紫がかった
            // グレー、宣言名＝紫）。Bold はフォントに実体が無いと崩れやすい（Monaco 等）ので、
            // 宣言名（def/class の名前・YAML のキー）は書体を変えずに色だけで見分けさせる。
            let keywordColor = NSColor.systemBlue
            let stringColor = NSColor.systemRed
            let numberColor = NSColor.systemTeal
            let commentColor = NSColor.secondaryLabelColor
            let definitionColor = NSColor.systemIndigo
            for span in spans {
                let attrs: [NSAttributedString.Key: Any]
                switch span.role {
                case .comment:    attrs = [.foregroundColor: commentColor]
                case .string:     attrs = [.foregroundColor: stringColor]
                case .number:     attrs = [.foregroundColor: numberColor]
                case .keyword:    attrs = [.foregroundColor: keywordColor]
                case .definition: attrs = [.foregroundColor: definitionColor]
                }
                lm.addTemporaryAttributes(attrs, forCharacterRange: span.range)
            }
        }
    }

    private func emitState() {
        let state = ViewerState(
            encodingName: encoding.displayName,
            lineCount: lineCount(of: logicalText),
            lineCountIsExact: true,
            // クリーン時は読み込み時の実ディスクサイズ（正確・安価）。編集中は保存されるバイト数をライブ計算。
            fileSize: isDirty ? liveByteSize : byteSize,
            indexProgress: 1.0,
            caret: caretPosition,
            charCount: (logicalText.count, selectedCharCount),
            decomposedKanaCount: DecomposedKana.count(in: logicalText)
        )
        onStateChange?(state)
        syncColumnRuler()   // キャレット桁・選択の帯はここで追従する
    }

    /// 選択範囲の文字数（書記素単位）。選択が無ければ 0。
    private var selectedCharCount: Int {
        let r = textView.selectedRange()
        guard r.length > 0 else { return 0 }
        return (textView.string as NSString).substring(with: r).count
    }

    /// 現在のバッファを保存したときのバイト数（EOL 正規化＋保存エンコード込み）。
    /// 表現不能なエンコードのときは UTF-8 での概算に落とす。
    private var liveByteSize: Int {
        let normalized = lineEnding.normalize(logicalText)
        let n = normalized.lengthOfBytes(using: encoding.stringEncoding)
        return (n > 0 || normalized.isEmpty) ? n : normalized.utf8.count
    }

    /// 行数（末尾に改行がなければその行も 1 行として数える）。空文字列は 0 行。
    private func lineCount(of s: String) -> Int {
        if s.isEmpty { return 0 }
        var count = 0
        for ch in s where ch == "\n" { count += 1 }
        return s.hasSuffix("\n") ? count : count + 1
    }
}

#if DEBUG
extension EditableViewer {
    var _testText: String { textView.string }
    var _testEncoding: DetectedEncoding { encoding }
    var _testLineEnding: LineEnding { lineEnding }
    func _testSetText(_ s: String) { textView.string = s; invalidateLineIndex(); setDirty(true) }
    func _testSelect(_ range: NSRange) { textView.setSelectedRange(range) }
    /// 貼り付けの通知が、このペインの `onDecomposedPaste` へ届くか（`canEdit` の門を通るか）を、貼り付けの経路に頼らず確かめる。
    func _testNotifyDecomposedPaste(_ n: Int) { textView.onDecomposedPaste?(n) }
    /// 打鍵と同じ経路（置換 → didChangeText → textDidChange）で、範囲を置き換える。
    func _testEdit(range: NSRange, with text: String) {
        textView.textStorage?.replaceCharacters(in: range, with: text)
        textView.didChangeText()
    }
    var _testSelection: NSRange { textView.selectedRange() }
    /// 折り返しているか（桁ルーラーは折り返しを切るので、その確認に使う）。
    var _testWrapsText: Bool { textView.textContainer?.widthTracksTextView ?? false }
    var _testColumnGuides: [Int] { textView.columnGuides.columns }
    /// ルーラーが「1 桁目はここ」と思っている x（ペイン座標・スクロール量を戻したもの）。
    var _testRulerColumnOneX: CGFloat { syncColumnRuler(); return columnRuler.contentInset }
    /// 本文の 1 文字目が実際に描かれている x（同じくペイン座標）。この 2 つは一致しなければならない。
    var _testFirstGlyphX: CGFloat? {
        guard let lm = textView.layoutManager, let tc = textView.textContainer,
              (textView.string as NSString).length > 0 else { return nil }
        lm.ensureLayout(for: tc)
        let rect = lm.boundingRect(forGlyphRange: NSRange(location: 0, length: 1), in: tc)
        let x = rect.minX + textView.textContainerOrigin.x
        return textView.convert(NSPoint(x: x, y: 0), to: columnRuler).x
            + scrollView.contentView.bounds.origin.x
    }
    /// ルーラーをクリックしたのと同じこと（当たり判定は `ColumnGuides.nearest` 側でテスト済み）。
    func _testToggleColumnGuide(_ column: Int) { toggleColumnGuide(column) }
    @discardableResult func _testFieldTab(backwards: Bool = false) -> Bool { moveCaretToField(backwards: backwards) }
    var _testRulerHint: String? { alignHint() }
    @discardableResult func _testMoveColumnGuide(_ from: Int, to: Int) -> Bool { moveColumnGuide(from, to: to) }
    var _testColumnGuidesHidden: Bool { textView.columnGuidesHidden }
    var _testMatchCount: Int { matches.count }
    var _testMatchesCapped: Bool { matchesCapped }
    static var _testMatchCap: Int { matchCap }
    var _testCurrentMatch: Int { currentMatch }
    var _testSearchInvalid: Bool { searchInvalid }
    /// アンドゥ 1 回。自動グループ（groupsByEvent）はイベントループの一巡で閉じるので、
    /// テストでは先にループを回してから戻す。
    func _testRedo() { textView.undoManager?.redo() }
    func _testUndo() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        textView.undoManager?.undo()
    }
    @discardableResult func _testWrite(to url: URL) -> Bool { write(to: url) }
    var _testJsonQueryActive: Bool { jsonQueryActive }
    var _testIsMarkdownFile: Bool { currentLanguage == .markdown }
    var _testCodeLanguage: CodeSyntax.Language? {
        if case .code(let lang) = currentLanguage { return lang }
        return nil
    }
    func _testMarkdownColor(at location: Int) -> NSColor? {
        textView.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: location,
                                                    effectiveRange: nil) as? NSColor
    }
    func _testMarkdownFontTraits(at location: Int) -> NSFontDescriptor.SymbolicTraits {
        guard let font = textView.layoutManager?.temporaryAttribute(.font, atCharacterIndex: location,
                                                                     effectiveRange: nil) as? NSFont else { return [] }
        return font.fontDescriptor.symbolicTraits
    }
    /// **本物の**（temporary ではない）textStorage 上のフォント。構造化表示の太字（1行目）が
    /// 元のテキストへ戻した後まで残っていないかを確かめるのに使う。
    func _testStoredFontTraits(at location: Int) -> NSFontDescriptor.SymbolicTraits {
        guard let font = textView.textStorage?.attribute(.font, at: location, effectiveRange: nil) as? NSFont
        else { return [] }
        return font.fontDescriptor.symbolicTraits
    }
    func _testHasStrikethrough(at location: Int) -> Bool {
        textView.layoutManager?.temporaryAttribute(.strikethroughStyle, atCharacterIndex: location,
                                                    effectiveRange: nil) != nil
    }
    /// 本物の Bold/Italic が無いフォント向けの合成（負の strokeWidth）が効いているか。
    func _testHasSyntheticBoldStroke(at location: Int) -> Bool {
        textView.layoutManager?.temporaryAttribute(.strokeWidth, atCharacterIndex: location,
                                                    effectiveRange: nil) != nil
    }
    func _testRefreshMarkdownHighlight() { applySyntaxHighlight() }
    /// クエリバーに式を入力したときと同じ経路（バーの UI に依存せず評価だけ走らせる）。
    func _testRunJsonQuery(_ expr: String) { runJsonQuery(expr) }
}
#endif
