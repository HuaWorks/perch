import Foundation

struct DeepSeekBalance {
    let total: String
    let toppedUp: String?
    let granted: String?

    init?(_ info: Object) {
        guard let currency = info["currency"] as? String, !currency.isEmpty,
              let amount = info["total_balance"] as? String, !amount.isEmpty else { return nil }
        let prefix: String
        switch currency {
        case "CNY": prefix = "¥"
        case "USD": prefix = "US$"
        default: prefix = currency + " "
        }
        total = prefix + amount
        toppedUp = (info["topped_up_balance"] as? String).map { prefix + $0 }
        granted = (info["granted_balance"] as? String).map { prefix + $0 }
    }
}
