//
//  RichTextAccessoryView.swift
//  KidBox
//

import UIKit
import SwiftUI
import Combine

// MARK: - RichTextToolbarModel

final class RichTextToolbarModel: ObservableObject {
    @Published var isExpanded: Bool      = false
    @Published var isBold: Bool          = false
    @Published var isItalic: Bool        = false
    @Published var isUnderline: Bool     = false
    @Published var isStrikethrough: Bool = false
    @Published var blockStyle: NoteBlockStyle = .body

    enum ActiveList: Equatable { case none, bullet, number, checklist }
    @Published var activeList: ActiveList = .none

    /// Lo stato si ricalcola a ogni tasto e a ogni movimento del cursore:
    /// riassegnare un @Published, anche con lo stesso valore, ridisegna la
    /// barra. Si pubblica solo ciò che cambia davvero.
    func update(bold: Bool, italic: Bool, underline: Bool, strikethrough: Bool,
                list: ActiveList, block: NoteBlockStyle) {
        if isBold != bold { isBold = bold }
        if isItalic != italic { isItalic = italic }
        if isUnderline != underline { isUnderline = underline }
        if isStrikethrough != strikethrough { isStrikethrough = strikethrough }
        if activeList != list { activeList = list }
        if blockStyle != block { blockStyle = block }
    }
}

// MARK: - RichTextAccessoryView

/// Barra di formattazione sopra la tastiera (inputAccessoryView).
///
/// Il pannello «Formato» (Aa) **non** è più una vista aggiunta alla finestra:
/// diventa la `inputView` della text view e prende il posto della tastiera,
/// come in Note di Apple. Così vive e muore con il first responder: salvando,
/// chiudendo la tastiera (anche trascinando) o uscendo dall'editor sparisce
/// insieme a lei. Prima restava a schermo in fondo alla pagina, perché solo il
/// pulsante della tastiera lo chiudeva.
final class RichTextAccessoryView: UIToolbar {

    private weak var textView: UITextView?
    let model = RichTextToolbarModel()

    private var barHost: UIHostingController<NoteLiquidBarView>?
    private var panelView: RichTextFormatInputView?
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Init

    init(onDismiss: @escaping () -> Void) {
        super.init(frame: CGRect(x: 0, y: 0, width: UIScreen.main.bounds.width, height: 44))
        autoresizingMask = [.flexibleWidth]

        // ✅ Con ignoresSafeArea(.keyboard) sulla UITextView, il blur nativo di UIToolbar
        //    non funziona più correttamente (diventa trasparente).
        //    Usiamo uno sfondo esplicito con UIVisualEffectView che replica il materiale
        //    della tastiera in modo affidabile in qualsiasi contesto.
        barStyle      = .default
        isTranslucent = true
        setBackgroundImage(UIImage(), forToolbarPosition: .any, barMetrics: .default)
        setShadowImage(UIImage(), forToolbarPosition: .any)

        let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
        blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        blur.frame = bounds
        insertSubview(blur, at: 0)

        let sep = UIView()
        sep.backgroundColor  = UIColor.separator.withAlphaComponent(0.4)
        sep.autoresizingMask = [.flexibleWidth]
        sep.frame            = CGRect(x: 0, y: 0, width: bounds.width, height: 0.33)
        addSubview(sep)

        let barView = NoteLiquidBarView(
            model: model,
            onCommand: { [weak self] cmd in self?.run(cmd) },
            onDismiss: onDismiss
        )
        let barHost = UIHostingController(rootView: barView)
        barHost.view.backgroundColor  = .clear
        barHost.view.isOpaque         = false
        barHost.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        barHost.view.frame            = bounds
        addSubview(barHost.view)
        self.barHost = barHost

        model.$isExpanded
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] expanded in self?.setPanelVisible(expanded) }
            .store(in: &cancellables)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 44)
    }

    // MARK: - Comandi

    private func run(_ cmd: RichTextCommand) {
        guard let tv = textView else { return }
        RichTextFormatter.toggle(cmd, in: tv)
        refreshFromTextView()
        // ⚠️ `toggle` modifica direttamente il textStorage: UIKit non
        //    chiama `textViewDidChange`, quindi senza questa notifica
        //    liste/checklist/grassetto applicati dalla toolbar non
        //    finivano nel binding e andavano persi al salvataggio.
        tv.delegate?.textViewDidChange?(tv)
    }

    // MARK: - Pannello Formato al posto della tastiera

    private func setPanelVisible(_ visible: Bool) {
        guard let tv = textView else { return }
        if visible {
            // Il pannello ha senso solo con l'editor attivo.
            guard tv.isFirstResponder else { model.isExpanded = false; return }
            if panelView == nil {
                panelView = RichTextFormatInputView(model: model,
                                                    onCommand: { [weak self] in self?.run($0) },
                                                    onClose: { [weak self] in self?.model.isExpanded = false })
            }
            guard tv.inputView !== panelView else { return }
            tv.inputView = panelView
            tv.reloadInputViews()
        } else {
            guard tv.inputView != nil else { return }
            tv.inputView = nil
            // Se l'editor non ha più il focus non c'è niente da ricaricare:
            // alla prossima apertura tornerà la tastiera.
            if tv.isFirstResponder { tv.reloadInputViews() }
        }
    }

    /// Chiamata quando l'editor perde il focus (salvataggio, tastiera chiusa,
    /// uscita): il prossimo tocco deve riaprire la tastiera, non il pannello.
    func collapseForEndEditing() {
        if model.isExpanded { model.isExpanded = false }
        textView?.inputView = nil
    }

    // MARK: - Attach

    func attach(to tv: UITextView) {
        textView = tv
        refreshFromTextView()
    }

    // MARK: - Refresh stato toolbar

    func refreshFromTextView() {
        guard let tv = textView else { return }
        NoteRichTextStore.refresh(model, from: tv)
    }
}

// MARK: - RichTextFormatInputView

/// Il pannello «Formato» mostrato al posto della tastiera.
final class RichTextFormatInputView: UIInputView {

    private var host: UIHostingController<NoteLiquidPanelView>?

    init(model: RichTextToolbarModel,
         onCommand: @escaping (RichTextCommand) -> Void,
         onClose: @escaping () -> Void) {
        super.init(frame: CGRect(x: 0, y: 0, width: UIScreen.main.bounds.width, height: 270),
                   inputViewStyle: .keyboard)
        allowsSelfSizing = true
        autoresizingMask = [.flexibleWidth]
        let host = UIHostingController(rootView: NoteLiquidPanelView(model: model,
                                                                     onCommand: onCommand,
                                                                     onClose: onClose))
        host.view.backgroundColor = .clear
        host.view.isOpaque = false
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.view.topAnchor.constraint(equalTo: topAnchor),
            host.view.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor),
        ])
        self.host = host
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 270)
    }
}
