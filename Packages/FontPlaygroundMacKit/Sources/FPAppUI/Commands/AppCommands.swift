import SwiftUI

public struct AppCommands: Commands {
    @Bindable var model: AppModel
    public init(model: AppModel) { self.model = model }
    public static var menuOrder: [MenuCommand] { MenuCommand.allCases }
    public var body: some Commands {
        let state = model.commandState
        CommandGroup(replacing: .appInfo) { items(.appInfo, state: state) }
        CommandGroup(replacing: .newItem) { items(.newItem, state: state) }
        CommandGroup(before: .saveItem) { items(.beforeSaveItem, state: state) }
        CommandGroup(after: .pasteboard) { items(.afterPasteboard, state: state) }
        CommandGroup(before: .toolbar) {
            items(.beforeToolbar, state: state)
            Menu(ShellText.sampleText) { items(.sampleSubmenu, state: state) }
        }
        SidebarCommands()
        CommandMenu(ShellText.fontMenu) {
            command(.chooseMainFont, state: state)
            Menu(ShellText.addFontFor) { items(.addFontForSubmenu, state: state) }.disabled(!state.canAddFontFor)
            Divider()
            command(.advanced, state: state)
        }
        CommandGroup(replacing: .help) { items(.help, state: state) }
    }
    @ViewBuilder private func items(_ placement: MenuPlacement, state: CommandState) -> some View {
        ForEach(Self.menuOrder.filter { $0.placement == placement }, id: \.self) { item in
            if item == .addFontForAnyLanguage { Divider() }
            command(item, state: state)
        }
    }
    @ViewBuilder func command(_ item: MenuCommand, state: CommandState) -> some View {
        if item == .colourByFont {
            Toggle(ShellText.colourByFont, isOn: $model.colourByFont)
        } else {
            Button(state.title(item)) { perform(item) }.keyboardShortcut(item.shortcut).disabled(
                !state.isEnabled(item))
        }
    }
    private func perform(_ item: MenuCommand) {
        switch item {
        case .about: model.showAbout()
        case .donate: model.openDonation()
        case .startOver: model.startOver()
        case .addFontFolder: model.addFontFolder()
        case .rescanFonts: model.rescanFonts()
        case .saveCopy: model.build.saveCopy()
        case .install: model.build.install()
        case .showInFinder: model.build.showInFinder()
        case .openInFontBook: model.build.openInFontBook()
        case .uninstall: model.build.uninstall()
        case .findFont: model.findFont()
        case .colourByFont: model.colourByFont.toggle()
        case .bigger: model.zoomPreviewIn()
        case .smaller: model.zoomPreviewOut()
        case .actualSize: model.resetPreviewZoom()
        case .sample(let id): model.applySample(id: id)
        case .sidebar: break  // SidebarCommands uses the native responder chain.
        case .chooseMainFont:
            model.openPicker(PickRequest(languageID: "latin", replaceKey: model.structuralRecipe.main?.key))
        case .addFontFor(let id): model.openPicker(PickRequest(languageID: id))
        case .addFontForAnyLanguage: model.openPicker(PickRequest(languageID: "any"))
        case .advanced: model.toggleAdvanced()
        case .help: model.openHelp()
        }
    }
}
