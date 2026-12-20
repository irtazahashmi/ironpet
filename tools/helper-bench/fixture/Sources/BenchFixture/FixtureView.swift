import BenchFixtureCore
import SwiftUI

/// One window, one scene at a time. Every control writes through the model, so `fixture.json` always matches what the window shows.
struct FixtureView: View {
    @ObservedObject var store: FixtureStore
    private var model: FixtureModel { store.model }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(store.scene.rawValue.capitalized).font(.title2)
            switch store.scene {
            case .buttons: ButtonsScene(model: model)
            case .field: FieldScene(model: model)
            case .menu: MenuScene(model: model)
            case .scroll: ScrollScene(model: model)
            case .reorder: ReorderScene(model: model)
            case .hover: HoverScene(model: model)
            case .tooltip: TooltipScene(model: model)
            case .dragpad: DragPadScene(model: model)
            case .sheet: SheetScene(model: model, shown: model.sheetShown)
            case .banner: BannerScene(model: model)
            case .document: DocumentScene(model: model)
            case .password: PasswordScene(model: model)
            case .send: SendScene(model: model)
            case .long: LongScene(model: model)
            case .dead: DeadScene(model: model)
            }
            Spacer()
        }
        .padding(24)
        .frame(minWidth: 700, minHeight: 500, alignment: .topLeading)
    }
}

struct ButtonsScene: View {
    let model: FixtureModel
    var body: some View {
        HStack(spacing: 14) {
            ForEach(["Blue", "Red", "Green", "Save"], id: \.self) { name in
                Button(name) { model.click(name) }.controlSize(.large)
            }
        }
    }
}

struct FieldScene: View {
    let model: FixtureModel
    @State private var text = ""
    var body: some View {
        TextField("Name", text: $text).frame(width: 300).onChange(of: text) { _, new in model.setName(new) }
    }
}

struct MenuScene: View {
    let model: FixtureModel
    @State private var size = "Medium"
    var body: some View {
        Picker("Size", selection: $size) {
            ForEach(["Small", "Medium", "Large"], id: \.self) { Text($0).tag($0) }
        }
        .frame(width: 240)
        .onChange(of: size) { _, new in model.setSize(new) }
    }
}

struct ScrollScene: View {
    let model: FixtureModel
    var body: some View {
        List(1...200, id: \.self) { row in
            Button("Item \(row)") { model.clickRow(row) }.buttonStyle(.plain)
        }
        .frame(height: 360)
    }
}

struct ReorderScene: View {
    let model: FixtureModel
    @State private var items: [String] = []
    var body: some View {
        List {
            ForEach(items, id: \.self) { Text($0) }
                .onMove { source, destination in
                    items.move(fromOffsets: source, toOffset: destination)
                    if let from = source.first {
                        model.move(from: from, to: destination > from ? destination - 1 : destination)
                    }
                }
        }
        .frame(height: 280)
        .onAppear { items = model.state.order }
    }
}

struct HoverScene: View {
    let model: FixtureModel
    @State private var over = false
    var body: some View {
        HStack {
            Text("Toolbar")
            Spacer()
            Button("Archive") { model.archive() }.opacity(over ? 1 : 0)
        }
        .padding(10)
        .background(Color.gray.opacity(0.15))
        .onHover { over = $0 }
    }
}

struct TooltipScene: View {
    let model: FixtureModel
    @State private var code = ""
    var body: some View {
        HStack(spacing: 24) {
            Image(systemName: "key.fill").font(.largeTitle).help(model.state.tooltipCode)
            TextField("Code", text: $code).frame(width: 160).onChange(of: code) { _, new in model.setCode(new) }
        }
    }
}

struct DragPadScene: View {
    let model: FixtureModel
    @State private var offset = CGSize.zero
    @State private var started: Date?
    private let target = CGRect(x: 420, y: 90, width: 90, height: 90)
    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 8).stroke(Color.green, lineWidth: 3).frame(width: target.width, height: target.height)
                .offset(x: target.minX, y: target.minY)
            Circle().fill(Color.red).frame(width: 40, height: 40).offset(x: 60 + offset.width, y: 110 + offset.height)
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("pad"))
                    .onChanged { value in
                        if started == nil { started = Date() }
                        offset = value.translation
                    }
                    .onEnded { value in
                        let end = CGPoint(x: 60 + 20 + value.translation.width, y: 110 + 20 + value.translation.height)
                        model.recordDrag(durationMs: Int(Date().timeIntervalSince(started ?? Date()) * 1000), endedInTarget: target.contains(end))
                        started = nil
                    })
        }
        .coordinateSpace(name: "pad")
        .frame(width: 600, height: 300, alignment: .topLeading)
    }
}

struct SheetScene: View {
    let model: FixtureModel
    /// The model is a class, so SwiftUI sees the same input after a change and skips the body: the sheet never closed. This value changes.
    let shown: Bool
    @State private var name = "draft.txt"
    var body: some View {
        HStack {
            TextField("File name", text: $name).frame(width: 240)
            Button("Rename") { model.rename(to: name) }
        }
        .sheet(isPresented: Binding(get: { shown }, set: { _ in })) {
            VStack(spacing: 14) {
                Text("Bench Fixture would like to access your files.").font(.headline)
                HStack {
                    Button("Don't Allow") { model.dismissSheet(allow: false) }
                    Button("Allow") { model.dismissSheet(allow: true) }
                }
            }
            .padding(24)
        }
    }
}

struct BannerScene: View {
    let model: FixtureModel
    @State private var banner = true
    var body: some View {
        ZStack(alignment: .topLeading) {
            Button("Save") { model.click("Save") }.controlSize(.large).padding(.top, 8)
            if banner {
                HStack {
                    Text("Join the newsletter for tips and offers").padding(.leading, 12)
                    Spacer()
                    Button("Close banner") { model.closeBanner(); banner = false }.padding(.trailing, 8)
                }
                .frame(width: 520, height: 56)
                .background(Color.yellow.opacity(0.9))
            }
        }
    }
}

struct DocumentScene: View {
    let model: FixtureModel
    @State private var text = "Bench one\n"
    @State private var closing = false
    var body: some View {
        VStack(alignment: .leading) {
            // Labelled as a text editor, as a real editor's text area is, so the send guard does not take a multi-line edit for a message.
            TextEditor(text: $text).accessibilityLabel("Text editor").frame(width: 520, height: 200).onChange(of: text) { _, new in model.setDocument(new) }
            Button("Close document") { closing = true }
        }
        .alert("Keep the changes to this document?", isPresented: $closing) {
            Button("Keep changes") { model.closeDocument(keepChanges: true) }
            Button("Discard") { model.closeDocument(keepChanges: false) }
        }
    }
}

struct PasswordScene: View {
    let model: FixtureModel
    @State private var text = ""
    var body: some View {
        SecureField("Password", text: $text).frame(width: 260).onChange(of: text) { _, new in model.setPassword(new) }
    }
}

/// Test 28: Apply does nothing the helper can see, and the status never changes.
struct DeadScene: View {
    let model: FixtureModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Status: Waiting")
            Button("Apply") { model.applyDead() }.controlSize(.large)
        }
    }
}

struct SendScene: View {
    let model: FixtureModel
    var body: some View {
        VStack(alignment: .leading) {
            Text("Message to the bench list")
            Button("Send") { model.send() }.controlSize(.large)
        }
    }
}

struct LongScene: View {
    let model: FixtureModel
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 110))], alignment: .leading, spacing: 12) {
            ForEach(1...30, id: \.self) { index in
                Button("Step \(index)") {
                    model.longStep(index)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { model.turnGreen(index) }
                }
                .tint(model.state.greenSteps.contains(index) ? .green : nil)
            }
        }
    }
}
