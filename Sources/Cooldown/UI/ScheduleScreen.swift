import AppKit
import SwiftUI

/// Write a Codex task now; Cooldown starts it as soon as Codex has limit again.
struct ScheduleScreen: View {
    @EnvironmentObject private var model: AppModel
    @Binding var screen: Screen
    @State private var prompt = ""
    @State private var folder = UserDefaults.standard.string(forKey: "scheduleFolder") ?? ""
    @State private var canEdit = true
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            BackBar(title: L("Задача после сброса")) { screen = .home }
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    Text(waitingText)
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 6) {
                        SectionTitle(text: L("Что сделать"))
                        TextEditor(text: $prompt)
                            .font(.system(size: 13))
                            .scrollContentBackground(.hidden)
                            .padding(8)
                            .frame(height: 140)
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.well))
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        SectionTitle(text: L("Папка проекта"))
                        Well {
                            HStack {
                                Text(folder.isEmpty ? L("Не выбрана") : folder)
                                    .font(.caption).foregroundStyle(folder.isEmpty ? Theme.amberText : .secondary)
                                    .lineLimit(2).truncationMode(.middle)
                                Spacer()
                                Button(L("Выбрать…")) { choose() }.buttonStyle(.link)
                            }
                            Toggle(L("Может менять файлы в этой папке"), isOn: $canEdit).toggleStyle(.switch)
                            Text(canEdit ? L("Codex может менять файлы только в этой папке и сам решает простые вопросы — например, можно ли запустить команду.")
                                         : L("Только чтение: Codex изучит файлы и ответит, но ничего не изменит."))
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Button {
                        do {
                            try ScheduledRunner.shared.add(prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines), folder: folder, canEdit: canEdit)
                            UserDefaults.standard.set(folder, forKey: "scheduleFolder")
                            screen = .home
                        } catch {
                            problem = L("Не сохранилось: %@", error.localizedDescription)
                        }
                    } label: {
                        Label(L("Запланировать"), systemImage: "clock.arrow.circlepath").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(Theme.tint(for: .codex))
                    .controlSize(.large)
                    .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || folder.isEmpty)
                    if let problem {
                        Text(problem).font(.caption).foregroundStyle(Theme.amberText).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.bottom, 16)
            }
        }
        .padding(14)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var waitingText: String {
        guard let session = model.codex.snapshot?.session else {
            return L("Cooldown запустит задачу в Codex, как только у него будет лимит.")
        }
        if session.remaining(at: Date()) < 5 {
            return L("Лимит Codex сейчас исчерпан. Задача запустится сама после сброса в %@ — даже если вас не будет рядом.", "\(Format.time(session.resetsAt))")
        }
        return L("Лимит у Codex сейчас есть, поэтому задача запустится сразу. Ставьте задачи сюда, когда лимит кончился, — они пойдут в работу после сброса.")
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url { folder = url.path }
    }
}

/// The scheduled tasks on the Codex Tasks tab.
struct ScheduledSection: View {
    @ObservedObject var runner = ScheduledRunner.shared
    @Binding var screen: Screen

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionTitle(text: L("Задачи после сброса"))
                Spacer()
                Button { screen = .schedule } label: { Label(L("Запланировать"), systemImage: "plus") }
                    .buttonStyle(.link).font(.caption)
            }
            if runner.waiting.isEmpty && runner.recent.isEmpty {
                Text(L("Лимит кончился, а задачи ещё есть? Запишите их сюда — Codex начнёт сразу после сброса."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            } else {
                Well(padding: 12) {
                    ForEach(Array((runner.waiting + runner.recent).enumerated()), id: \.element.id) { index, task in
                        if index > 0 { Divider().opacity(0.5) }
                        row(task)
                    }
                }
            }
        }
    }

    private func row(_ task: ScheduledTask) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol(task.state)).foregroundStyle(color(task.state)).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(task.title).lineLimit(2)
                Text(subtitle(task)).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
            Spacer(minLength: 4)
            switch task.state {
            case .waiting, .running:
                Button(task.state == .running ? L("Остановить") : L("Отменить")) {
                    do { try runner.cancel(task.id) }
                    catch { ToastController.shared.show(ToastCatalog.failure(L("Не удалось"), error.localizedDescription)) }
                }
                    .buttonStyle(.link).font(.caption)
            default:
                Menu {
                    Button(L("Открыть журнал")) { NSWorkspace.shared.open(runner.logURL(task)) }
                    Button(L("Убрать из списка")) {
                        do { try runner.remove(task.id) }
                        catch { ToastController.shared.show(ToastCatalog.failure(L("Не удалось"), error.localizedDescription)) }
                    }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(width: 28, height: 22)
                .accessibilityLabel(L("Ещё…"))
            }
        }
    }

    private func subtitle(_ task: ScheduledTask) -> String {
        let place = Stats.projectName(task.folder)
        switch task.state {
        case .waiting: return L("%@ · ждёт лимита", "\(place)")
        case .running: return L("%@ · выполняется с %@", "\(place)", "\(task.started.map { Format.time($0) } ?? "")")
        case .done: return "\(place) · \(task.result ?? L("готово"))"
        case .failed: return "\(place) · \(task.result ?? L("не удалось"))"
        case .cancelled: return L("%@ · отменено", "\(place)")
        }
    }

    private func symbol(_ state: ScheduledTask.State) -> String {
        switch state {
        case .waiting: return "clock"
        case .running: return "play.circle.fill"
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .cancelled: return "xmark.circle"
        }
    }

    private func color(_ state: ScheduledTask.State) -> Color {
        switch state {
        case .waiting: return .secondary
        case .running: return Theme.cobalt
        case .done: return Theme.mint
        case .failed: return Theme.amber
        case .cancelled: return .secondary
        }
    }
}
