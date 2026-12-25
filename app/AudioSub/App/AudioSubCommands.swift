import AppKit
import SwiftUI

/// Команды меню-бара. Старт и стоп без сочетания: глобальный хоткей уже занят настройкой записи.
struct AudioSubCommands: Commands {
    @ObservedObject var model: CaptureModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Настройки…") {
                openSection(.settings)
            }
            .keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(replacing: .pasteboard) {
            Button("Вырезать") {
                NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil)
            }
            .keyboardShortcut("x", modifiers: .command)
            Button("Копировать") {
                copy()
            }
            .keyboardShortcut("c", modifiers: .command)
            Button("Вставить") {
                NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
            }
            .keyboardShortcut("v", modifiers: .command)
            Button("Выбрать все") {
                NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
            }
            .keyboardShortcut("a", modifiers: .command)
            Divider()
            Button("Найти…") {
                find()
            }
            .keyboardShortcut("f", modifiers: .command)
        }
        CommandMenu("Запись") {
            Button(model.isRecording ? "Остановить запись" : "Начать запись") {
                Task {
                    if model.canStop {
                        await model.recording.stop()
                    } else {
                        await model.recording.start()
                    }
                }
            }
            .disabled(model.phase == .stopping || (model.isBusy && !model.canStop))
        }
    }

    private func openSection(_ section: AppSection) {
        model.requestedSection = section.rawValue
        openWindow(id: MainWindow.windowID)
        NSApp.activate()
    }

    private func find() {
        model.searchFocusTick += 1
        openSection(.history)
    }

    /// Поле ввода копирует своё выделение. Иначе — как кнопка читалки: выделение или вся запись.
    private func copy() {
        if let text = NSApp.keyWindow?.firstResponder as? NSTextView, text.isFieldEditor {
            NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
            return
        }
        if let historyCopyHandler = model.historyCopyHandler {
            historyCopyHandler()
            return
        }
        NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
    }
}
