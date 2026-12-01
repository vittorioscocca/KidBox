//
//  NoteLiquidToolbar.swift
//  KidBox
//
//  Contiene tutta la UI della toolbar:
//    • LiquidPressStyle      – stile bottone spring
//    • NoteLiquidBarView     – barra 44pt fissa (vive in inputAccessoryView)
//    • NoteLiquidPanelView   – pannello «Formato» (prende il posto della tastiera)
//

import SwiftUI

// MARK: - Press style

struct LiquidPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.83 : 1.0)
            .animation(.spring(response: 0.17, dampingFraction: 0.52),
                       value: configuration.isPressed)
    }
}

// MARK: - NoteLiquidBarView  (44pt, sempre visibile sopra la tastiera)

struct NoteLiquidBarView: View {
    @ObservedObject var model: RichTextToolbarModel
    let onCommand: (RichTextCommand) -> Void
    let onDismiss: () -> Void
    
    private let btnSize: CGFloat  = 36
    private let iconSize: CGFloat = 18
    
    var body: some View {
        HStack(spacing: 0) {
            aaButton
            sep()
            
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    // Inline
                    icon("bold",          on: model.isBold)          { onCommand(.bold) }
                        .accessibilityLabel(Text("Grassetto"))
                    icon("italic",        on: model.isItalic)        { onCommand(.italic) }
                        .accessibilityLabel(Text("Corsivo"))
                    icon("underline",     on: model.isUnderline)     { onCommand(.underline) }
                        .accessibilityLabel(Text("Sottolineato"))
                    icon("strikethrough", on: model.isStrikethrough) { onCommand(.strikethrough) }
                        .accessibilityLabel(Text("Barrato"))
                    sep()
                    // Liste (mutuamente esclusive)
                    icon("list.bullet",
                         on: model.activeList == .bullet)   { onCommand(.bullet) }
                    icon("list.number",
                         on: model.activeList == .number)   { onCommand(.number) }
                    icon(model.activeList == .checklist
                         ? "checkmark.circle.fill"
                         : "checkmark.circle",
                         on: model.activeList == .checklist) { onCommand(.checklist) }
                    sep()
                    // Indentazione
                    icon("decrease.indent", on: false) { onCommand(.indentLess) }
                    icon("increase.indent", on: false) { onCommand(.indentMore) }
                }
                .padding(.horizontal, 4)
            }
            
            sep()
            
            // Chiudi tastiera
            Button(action: onDismiss) {
                Image(systemName: "keyboard.chevron.compact.down")
                    .font(.system(size: iconSize, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: btnSize, height: btnSize)
            }
            .buttonStyle(LiquidPressStyle())
            .accessibilityLabel(Text("Chiudi tastiera"))
            .padding(.trailing, 6)
        }
        .frame(height: 44)
        .padding(.leading, 6)
        // ✅ Sfondo trasparente: il colore lo fornisce RichTextAccessoryView (UIKit)
        //    con UIColor.systemGroupedBackground, identico alla tastiera.
        .background(Color.clear)
        // Il separatore in cima è gestito dal CALayer in RichTextAccessoryView.
    }
    
    // MARK: Aa button
    
    private var aaButton: some View {
        Button { model.isExpanded.toggle() } label: {
            Text("Aa")
                .font(.system(size: 16, weight: .semibold, design: .rounded))
                .foregroundStyle(model.isExpanded
                                 ? Color.accentColor
                                 : Color.primary.opacity(0.80))
                .frame(width: 46, height: btnSize)
                .background {
                    if model.isExpanded {
                        Capsule().fill(Color.accentColor.opacity(0.13))
                    }
                }
        }
        .buttonStyle(LiquidPressStyle())
        .accessibilityLabel(Text("Formato"))
        .padding(.horizontal, 2)
    }
    
    // MARK: Helpers
    
    private func icon(_ sf: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: sf)
                .font(.system(size: iconSize, weight: .medium))
                .foregroundStyle(on ? Color.accentColor : Color.primary.opacity(0.72))
                .frame(width: btnSize, height: btnSize)
                .background {
                    if on {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.accentColor.opacity(0.13))
                    }
                }
        }
        .buttonStyle(LiquidPressStyle())
    }
    
    private func sep() -> some View {
        Rectangle()
            .fill(Color.primary.opacity(0.10))
            .frame(width: 0.33, height: 18)
            .padding(.horizontal, 4)
    }
}

// MARK: - NoteLiquidPanelView  (pannello «Formato» al posto della tastiera)

/// Come il pannello Aa di Note: stili di paragrafo in cima, poi grassetto /
/// corsivo / sottolineato / barrato, poi elenchi e rientro. Prende il posto
/// della tastiera (vedi `RichTextFormatInputView`); la ✕ riporta la tastiera.
struct NoteLiquidPanelView: View {
    @ObservedObject var model: RichTextToolbarModel
    let onCommand: (RichTextCommand) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Formato")
                    .font(.system(size: 17, weight: .semibold))
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 24))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Chiudi"))
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    styleChip(.title)      { Text("Titolo").font(.system(size: 20, weight: .bold)) }
                    styleChip(.heading)    { Text("Intestazione").font(.system(size: 17, weight: .bold)) }
                    styleChip(.subheading) { Text("Sottotitolo").font(.system(size: 15, weight: .bold)) }
                    styleChip(.body)       { Text("Corpo").font(.system(size: 15)) }
                }
            }

            HStack(spacing: 10) {
                group {
                    toggle(on: model.isBold, label: Text("Grassetto")) {
                        Text(verbatim: "B").font(.system(size: 18, weight: .bold))
                    } action: { onCommand(.bold) }
                    toggle(on: model.isItalic, label: Text("Corsivo")) {
                        Text(verbatim: "I").font(.system(size: 18).italic())
                    } action: { onCommand(.italic) }
                    toggle(on: model.isUnderline, label: Text("Sottolineato")) {
                        Text(verbatim: "U").font(.system(size: 18)).underline()
                    } action: { onCommand(.underline) }
                    toggle(on: model.isStrikethrough, label: Text("Barrato")) {
                        Text(verbatim: "S").font(.system(size: 18)).strikethrough()
                    } action: { onCommand(.strikethrough) }
                }
            }

            HStack(spacing: 10) {
                group {
                    toggle(on: model.activeList == .bullet, label: Text("Elenco puntato")) {
                        Image(systemName: "list.bullet")
                    } action: { onCommand(.bullet) }
                    toggle(on: model.activeList == .number, label: Text("Elenco numerato")) {
                        Image(systemName: "list.number")
                    } action: { onCommand(.number) }
                    toggle(on: model.activeList == .checklist, label: Text("Checklist")) {
                        Image(systemName: "checklist")
                    } action: { onCommand(.checklist) }
                }
                group {
                    toggle(on: false, label: Text("Riduci rientro")) {
                        Image(systemName: "decrease.indent")
                    } action: { onCommand(.indentLess) }
                    toggle(on: false, label: Text("Aumenta rientro")) {
                        Image(systemName: "increase.indent")
                    } action: { onCommand(.indentMore) }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: Helpers

    private func styleChip<L: View>(_ style: NoteBlockStyle,
                                    @ViewBuilder label: () -> L) -> some View {
        let on = model.blockStyle == style
        return Button { onCommand(command(for: style)) } label: {
            label()
                .foregroundStyle(on ? Color.accentColor : Color.primary)
                .lineLimit(1)
                .padding(.horizontal, 14)
                .frame(height: 44)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(on ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.06))
                }
        }
        .buttonStyle(LiquidPressStyle())
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func command(for style: NoteBlockStyle) -> RichTextCommand {
        switch style {
        case .title:      return .title
        case .heading:    return .heading
        case .subheading: return .subheading
        case .body:       return .body
        }
    }

    private func group<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 0) { content() }
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            }
    }

    private func toggle<L: View>(on: Bool, label: Text,
                                 @ViewBuilder content: () -> L,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            content()
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(on ? Color.accentColor : Color.primary)
                .frame(maxWidth: .infinity)
                .frame(height: 42)
                .background {
                    if on {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.accentColor.opacity(0.15))
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(LiquidPressStyle())
        .accessibilityLabel(label)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
