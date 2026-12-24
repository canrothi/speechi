import AppKit

/// What the user has chosen a model for. Each use has a provider, model and effort of its own.
enum ModelUse: String {
    case command, translation

    /// What the user has saved; a model that no list names (any more) stays valid. `effort`: "" = the model has no such setting.
    var saved: (provider: ModelProvider, model: String, effort: String) {
        let values = UserDefaults.standard, provider = values.string(forKey: "\(rawValue)Provider").map { ModelProvider(rawValue: $0) } ?? .claude
        guard let provider, let model = values.string(forKey: "\(rawValue)Model"), !model.isEmpty else {
            return self == .command ? (.claude, "sonnet", "low") : (.claude, "haiku", ModelCatalog.saved(.claude).first { $0.id == "haiku" }.map { $0.efforts.first ?? "" } ?? "low")
        }
        return (provider, model, values.string(forKey: "\(rawValue)Effort") ?? "low")
    }

    func save(_ provider: ModelProvider, _ model: String, _ effort: String) {
        for (name, value) in [("Provider", provider.rawValue), ("Model", model), ("Effort", effort)] { UserDefaults.standard.set(value, forKey: rawValue + name) }
    }

    /// What is selected when the user changes to another provider.
    func first(of provider: ModelProvider, in list: [ModelChoice]) -> (model: String, effort: String) {
        if self == .command { return ((list.first { $0.id == provider.firstModel } ?? list.first)?.id ?? "", "low") }
        let choice = list.first { $0.id.contains(provider.smallModel) } ?? list.first
        return (choice?.id ?? "", choice?.efforts.first ?? "")
    }
}

/// What the programs offer: the last good lists at once, the new ones as soon as the programs have answered.
@MainActor
final class ModelLists {
    private(set) var lists = Dictionary(uniqueKeysWithValues: ModelProvider.allCases.map { ($0, ModelCatalog.saved($0)) })
    private(set) var problems: [ModelProvider: ModelFailure] = [:]

    func refresh(then: @escaping (ModelProvider) -> Void) {
        for provider in ModelProvider.allCases {
            Task {
                let answer = await ModelCatalog.load(provider)
                problems[provider] = nil
                switch answer {
                case .success(let list):
                    ModelCatalog.save(list, of: provider)
                    lists[provider] = list
                case .failure(let failure): problems[provider] = failure
                }
                then(provider)
            }
        }
    }
}

/// The popups for provider, model and effort of one use, and the warning of the provider that has one. The window gives them their places.
@MainActor
final class ModelPicker: NSObject {
    let providerPopup = NSPopUpButton(), modelPopup = NSPopUpButton(), effortPopup = NSPopUpButton()
    let warning = NSTextField(wrappingLabelWithString: "")
    private let use: ModelUse, lists: ModelLists, onProvider: () -> Void

    /// `onProvider`: another one is selected, so the warning may have come or gone.
    init(_ use: ModelUse, _ lists: ModelLists, onProvider: @escaping () -> Void) {
        (self.use, self.lists, self.onProvider) = (use, lists, onProvider)
        super.init()
        for provider in ModelProvider.allCases {
            providerPopup.addItem(withTitle: provider.title)
            providerPopup.lastItem?.representedObject = provider.rawValue
        }
        let saved = use.saved
        providerPopup.autoenablesItems = false
        providerPopup.selectItem(withTitle: saved.provider.title)
        providerPopup.target = self; providerPopup.action = #selector(providerChanged)
        modelPopup.target = self; modelPopup.action = #selector(modelChanged)
        warning.font = .systemFont(ofSize: 11)
        warning.textColor = .secondaryLabelColor
        fillProviders()
        fillModels(saved.model, saved.effort)
        showWarning()
    }

    var provider: ModelProvider { ModelProvider(rawValue: selected(providerPopup)) ?? .claude }

    func save() { use.save(provider, selected(modelPopup), selected(effortPopup)) }

    /// There is news about what this provider offers.
    func refresh(_ news: ModelProvider) {
        fillProviders()
        if news == provider { fillModels(selected(modelPopup), selected(effortPopup)) }
    }

    private func selected(_ popup: NSPopUpButton) -> String { popup.selectedItem?.representedObject as? String ?? "" }

    private func fillProviders() {
        for item in providerPopup.itemArray {
            guard let provider = (item.representedObject as? String).flatMap(ModelProvider.init) else { continue }
            let hasModels = lists.lists[provider]?.isEmpty == false
            let note: String? = switch lists.problems[provider]?.kind {
            case .missing: "\(provider.command) command not found"
            case .signedOut: "signed out: \(provider.signIn)"
            case .some: "its models could not be read"
            case nil: hasModels ? nil : "loading models…"
            }
            item.title = provider.title + (note.map { " (\($0))" } ?? "")
            item.isEnabled = hasModels || provider == use.saved.provider
        }
    }

    /// Keeps these two where the provider's list allows it.
    private func fillModels(_ model: String, _ effort: String) {
        let list = ModelChoice.offer(lists.lists[provider] ?? [], keeping: model, effort)
        modelPopup.removeAllItems()
        for choice in list {
            modelPopup.menu?.addItem(withTitle: choice.title, action: nil, keyEquivalent: "")
            modelPopup.lastItem?.representedObject = choice.id
        }
        modelPopup.selectItem(at: list.firstIndex { $0.id == model } ?? 0)
        fillEfforts(list.first { $0.id == selected(modelPopup) }?.efforts ?? [], effort)
    }

    private func fillEfforts(_ efforts: [String], _ effort: String) {
        effortPopup.removeAllItems()
        for name in efforts {
            effortPopup.addItem(withTitle: "Effort: \(name)" + (name == efforts[0] ? " (fastest)" : ""))
            effortPopup.lastItem?.representedObject = name
        }
        if efforts.isEmpty { effortPopup.addItem(withTitle: "No effort setting") }
        effortPopup.isEnabled = !efforts.isEmpty
        effortPopup.selectItem(at: efforts.firstIndex(of: effort) ?? 0)
    }

    private func showWarning() {
        warning.stringValue = provider.warning ?? ""
        warning.isHidden = provider.warning == nil
    }

    @objc private func providerChanged() {
        showWarning()
        let saved = use.saved, first = provider == saved.provider ? (saved.model, saved.effort) : use.first(of: provider, in: lists.lists[provider] ?? [])
        fillModels(first.0, first.1)
        onProvider()
    }

    @objc private func modelChanged() { fillModels(selected(modelPopup), selected(effortPopup)) }
}
