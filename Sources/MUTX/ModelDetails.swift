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
    private let standard = UsageRates()

    private func number(_ string: String) -> Double? {
        let value = Double(
            string.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: "."))
        return value.flatMap { $0.isFinite && $0 >= 0 && $0 <= 1_000_000 ? $0 : nil }
    }

    private var draft: ModelRate? {
        guard let fresh = number(input), let read = number(cached), let out = number(output),
            five.isEmpty || number(five) != nil, hour.isEmpty || number(hour) != nil
        else { return nil }
        return ModelRate(input: fresh, cached: read, write5m: number(five), write1h: number(hour), output: out)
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
            Divider()
            HStack {
                Text("API estimate").fontWeight(.medium)
                Spacer()
                let estimate = draft.flatMap { rate in
                    UsageRates(overrides: [model.id: rate]).estimate(
                        provider: model.provider, model: model.name, tokens: tokens)
                }
                Text(Readout.usd(estimate)).monospacedDigit()
            }
            Text(
                model.name == "Unknown"
                    ? "The log doesn’t identify the model. These tokens remain unpriced."
                    : "Use standard rates or set a local price per million tokens. Estimates exclude subscriptions, tools, long-context pricing and service-tier premiums."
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
            }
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
