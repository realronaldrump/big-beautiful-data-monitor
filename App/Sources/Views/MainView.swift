import SwiftUI
import MonitorEngine

struct MainView: View {
    @Bindable var model: MonitorModel
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        VStack(spacing: 0) {
            Header(model: model)
            Group {
                switch model.mainTab {
                case .now: NowView()
                case .day: DayView()
                case .month: MonthView()
                case .apps: AppsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(reduced ? .opacity : .opacity.combined(with: .scale(scale: 0.975)))
        }
        .animation(.easeInOut(duration: 0.28), value: model.mainTab)
        .foregroundStyle(Color.deepInk)
        .background(WaterBackdrop(quiet: model.mainTab == .apps))
        .sheet(item: $model.detail) { selection in
            AppDetailView(selection: selection)
                .environment(model)
                .environment(\.animationsActive, model.isWindowVisible)
                .developmentOverrides()
        }
        .environment(model)
        .environment(\.animationsActive, model.isWindowVisible)
        .developmentOverrides()
        .frame(minWidth: 720, minHeight: 640)
    }
}

private struct Header: View {
    @Bindable var model: MonitorModel

    var body: some View {
        HStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    WaveMark()
                    Text("Data Monitor").font(.system(size: 16, weight: .bold, design: .rounded)).fixedSize()
                }
                WaveMark()
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            WaveSwitch(selection: $model.mainTab, items: [
                .init(id: .now, name: "Now", symbol: "waveform.path"),
                .init(id: .day, name: "Day", symbol: "sun.max"),
                .init(id: .month, name: "Month", symbol: "calendar"),
                .init(id: .apps, name: "Apps", symbol: "square.grid.2x2")
            ])
            HStack(spacing: 5) {
                if let warning = model.warning {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Color.sunset)
                        .help(warning).accessibilityLabel(warning)
                }
                LiveSpeed(rate: model.currentRate)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 26)
        .padding(.top, 10)
        .padding(.bottom, 18)
    }
}
