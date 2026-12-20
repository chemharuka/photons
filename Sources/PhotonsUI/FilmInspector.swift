import SwiftUI
import PhotonsCore
import PhotonsLocalization

extension InspectorView {
    var filmCard: some View {
        let stock = session.edit.film.stock
        let supported = stock?.supportsMTF == true
        return InspectorCardShell(title: Section.film.title,
                                  reset: { selectFilm(nil) },
                                  accessory: { EmptyView() }) {
            filmPicker(Loc.t("胶片预设"), id: "film.stock", selection: Binding(
                get: { session.edit.film.stock }, set: { selectFilm($0) })) {
                Text(Loc.t("无")).tag(FilmStock?.none)
                Divider()
                ForEach(FilmStock.allCases, id: \.self) { item in
                    Text(item.displayName).tag(Optional(item))
                }
            }
            .help(stock?.displayName ?? Loc.t("无"))
            sliderRow(Loc.t("胶片曝光基准"), filmExposure, FilmSettings.exposureRange,
                      "%.2f EV", decimals: 2, enabled: stock != nil,
                      accessibilityID: "inspector.film.exposure",
                      onReset: { resets.field(\.film.exposure, label: Loc.t("胶片曝光基准")) }) {
                if !$0 { commitFilmExposure() }
            }
            .help(Loc.t("先调整胶片曝光基准，显色后自动反向补偿相同档数。影调、色彩、空间频率和颗粒随之变化。“明暗”里的曝光可独立调整。"))

            filmPicker(Loc.t("画幅"), id: "film.format", selection: filmFormat) {
                ForEach(FilmFormat.allCases, id: \.self) { format in
                    Text("\(format.displayName) · \(format.longEdgeMM.formatted()) mm").tag(format)
                }
            }
            .disabled(stock == nil)
            .help(Loc.t("把成片长边映射到所选画幅的长边，换算空间频率和颗粒大小。"))

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) { filmSwitches(supported) }
                VStack(alignment: .leading, spacing: 6) { filmSwitches(supported) }
            }
            if stock != nil && !supported {
                Text(Loc.t("此片种没有空间频率数据"))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func filmPicker<Value: Hashable, Content: View>(
        _ label: String, id: String, selection: Binding<Value>, @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .fixedSize()
            Spacer(minLength: 0)
            Picker(label, selection: selection, content: content)
                .labelsHidden()
                .controlSize(.mini)
                .pickerStyle(.menu)
                .frame(maxWidth: 186, alignment: .trailing)
                .accessibilityIdentifier("inspector." + id)
        }
    }

    @ViewBuilder
    private func filmSwitches(_ supportsMTF: Bool) -> some View {
        filmToggle(Loc.t("空间频率模拟"), help: Loc.t("按胶片的空间频率响应模拟细节。"),
                   id: "film.mtf", key: \.mtf, enabled: supportsMTF)
        filmToggle(Loc.t("颗粒模拟"), help: Loc.t("颗粒大小随画幅、片种和胶片曝光基准变化。颗粒在中间调最明显。"),
                   id: "film.grain", key: \.grain, enabled: session.edit.hasFilm)
    }

    private func filmToggle(_ label: String, help: String, id: String,
                            key: WritableKeyPath<FilmSettings, Bool>,
                            enabled: Bool) -> some View {
        Toggle(label, isOn: filmSwitch(key, label: label))
            .toggleStyle(.checkbox)
            .controlSize(.mini)
            .font(.system(size: SliderRowStyle.standard.labelSize, weight: .medium))
            .disabled(!enabled)
            .fixedSize()
            .help(help)
            .accessibilityIdentifier("inspector." + id)
    }

    func selectFilm(_ stock: FilmStock?) {
        session.applyEdit { $0.film.stock = stock }
        session.commitEdit(label: Section.film.title, coalesce: false)
    }

    var filmExposure: Binding<Double> {
        Binding(get: { session.edit.film.exposure }, set: { value in
            session.applyEdit { $0.film.exposure = Self.quantized(value, quantum: 0.01) }
        })
    }

    func commitFilmExposure() {
        // Save each release, even if the user has dragged back to the previous value.
        session.commitEdit(label: Loc.t("胶片曝光基准"), coalesce: false)
    }

    var filmFormat: Binding<FilmFormat> {
        Binding(get: { session.edit.film.format }, set: { value in
            session.applyEdit { $0.film.format = value }
            session.commitEdit(label: Loc.t("画幅"), coalesce: false)
        })
    }

    func filmSwitch(_ key: WritableKeyPath<FilmSettings, Bool>, label: String) -> Binding<Bool> {
        Binding(get: { session.edit.film[keyPath: key] }, set: { value in
            session.applyEdit { $0.film[keyPath: key] = value }
            session.commitEdit(label: label, coalesce: false)
        })
    }
}
