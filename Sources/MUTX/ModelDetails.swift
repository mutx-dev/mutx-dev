import MUTXCore
import SwiftUI

struct ModelDetails: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(Monitor.self) private var monitor
    let model: UsageModel
    let total: UsageTotal
    @State private var input = ""
    @State private var cached = ""
    @State private var five = ""
    @State private var hour = ""
    @State private var output = ""
    @State private var fast = ""
    private let standard = UsageRates()

    private func number(_ string: String) -> Double? {
        let value = Double(
            string.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
                .replacingOccurrences(of: "×", with: ""))
        return value.flatMap { $0.isFinite && $0 >= 0 && $0 <= 1_000_000 ? $0 : nil }
    }

    private var draft: ModelRate? {
        guard let fresh = number(input), let read = number(cached), let out = number(output),
            five.isEmpty || number(five) != nil, hour.isEmpty || number(hour) != nil,
            fast.isEmpty || number(fast) != nil
        else { return nil }
        return ModelRate(
            input: fresh, cached: read, write5m: number(five), write1h: number(hour), output: out,
            fast: number(fast))
    }

    var body: some View {
        let tokens = total.tokens
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 8) {
                Swatch(color: model.provider.tint)
                Text(model.provider.name)
                Spacer()
                Text(monitor.rates[model.id] == nil ? "Rates checked \(UsageRates.checkedOn)" : "Custom rates")
                    .foregroundStyle(Ink.muted)
            }
            Text(model.name).font(.system(size: 23, weight: .semibold)).tracking(-0.4).lineLimit(1)
                .truncationMode(.middle).textSelection(.enabled)
            HStack {
                Text("Type")
                Spacer()
                Text("Tokens")
                Text("USD / million").frame(width: 113, alignment: .trailing)
            }.font(.callout).foregroundStyle(Ink.muted)
            Divider()
            rateField("Fresh input", tokens.input, text: $input)
            rateField("Cached input", tokens.cached, text: $cached)
            if model.provider == .claude {
                rateField("Cache write · 5 min", tokens.write5m, text: $five)
                rateField("Cache write · 1 hour", tokens.write1h, text: $hour)
            }
            rateField("Output", tokens.output, text: $output)
            HStack {
                Text("Fast mode multiplier")
                Spacer()
                TextField("Unpriced", text: $fast)
                    .multilineTextAlignment(.trailing).frame(width: 113).disabled(model.name == "Unknown")
                    .accessibilityLabel("Fast mode multiplier")
            }
            Divider()
            HStack(spacing: 24) {
                detail("Per 1M tokens", total.perMillion.map { Readout.usd($0) } ?? "—")
                detail("Cache hit", total.cacheHitRate.map { Readout.percent($0, of: 1) } ?? "—")
                detail("Requests", total.requests.formatted())
                detail("Sessions", total.count.formatted())
            }
            Divider()
            HStack {
                Text("API estimate").fontWeight(.medium)
                Spacer()
                let estimate = draft.flatMap { rate -> Double? in
                    let rates = UsageRates(overrides: [model.id: rate])
                    var standard = tokens
                    standard.subtract(total.fastTokens)
                    guard
                        let plain = rates.estimate(
                            provider: model.provider, model: model.name, tokens: standard),
                        let quick =
                            total.fastTokens.total == 0
                            ? 0
                            : rates.estimate(
                                provider: model.provider, model: model.name, tokens: total.fastTokens,
                                speed: .fast)
                    else { return nil }
                    return plain + quick
                }
                Text(Readout.usd(estimate)).monospacedDigit()
            }
            Text(
                model.name == "Unknown"
                    ? "The log doesn’t identify the model. These tokens remain unpriced."
                    : "Use published rates or set a local price per million tokens. Fast mode multiplies every rate. Estimates exclude subscriptions, tools and long-context pricing."
            )
            .font(.callout).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 15) {
                Link("Published rates", destination: URL(string: UsageRates.source(for: model.provider))!)
                if monitor.rates[model.id] != nil {
                    Button("Reset") {
                        monitor.setRate(nil, for: model)
                        dismiss()
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save rates") {
                    if let draft { monitor.setRate(draft, for: model) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(
                    model.name == "Unknown" || draft == nil
                        || draft == standard.rate(provider: model.provider, model: model.name)
                        || draft == monitor.rates[model.id])
            }
        }
        .padding(26).frame(width: 492)
        .onAppear {
            if let rate = monitor.rates[model.id] ?? standard.rate(provider: model.provider, model: model.name)
            {
                input = String(rate.input)
                cached = String(rate.cached)
                five = rate.write5m.map { String($0) } ?? ""
                hour = rate.write1h.map { String($0) } ?? ""
                output = String(rate.output)
                fast = rate.fast.map { String($0) } ?? ""
            }
        }
    }

    private func detail(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout).foregroundStyle(Ink.muted)
            Text(value).font(.system(size: 15, weight: .medium, design: .rounded)).monospacedDigit()
        }
    }

    private func rateField(_ title: String, _ amount: Int64, text: Binding<String>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(amount.formatted()).monospacedDigit().textSelection(.enabled)
            TextField("—", text: text)
                .multilineTextAlignment(.trailing).frame(width: 113).disabled(model.name == "Unknown")
                .accessibilityLabel(title + " dollars per million tokens")
        }
    }
}
