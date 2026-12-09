import Foundation

/// 会话详情头部第二行「Mac 名 · 输出速度 · 余额」的纯取值/格式化逻辑
/// （AC-01～AC-11，DD-01/DD-04）。
///
/// 这里只放无副作用的函数：数据流与刷新时机在 `SessionViewModel`，视图只读
/// `headerMetricsDetailText`。速度与余额的格式化逐字移植 DSH 桌面端
/// （`formatTokensPerSecond`、`formatBalance`），避免手机端自造口径
/// （AC-02/DEC-01）。
enum SessionHeaderMetrics {

    // MARK: - 输出速度（AC-02/AC-03/AC-04）

    /// 桌面 `formatTokensPerSecond` 的逐字移植：
    /// `const c = Math.max(0, tps); return c >= 10 ? String(Math.round(c)) : String(Math.round(c*10)/10)`。
    ///
    /// 注意 `String(5.0)` 在桌面是 `"5"`（不是 `"5.0"`），这里保持一致；
    /// 无数据 / 非有限值 / 四舍五入后为 0 时返回 nil（AC-04 不显示 0、NaN）。
    static func speedNumberText(tokensPerSecond: Double) -> String? {
        guard tokensPerSecond.isFinite, tokensPerSecond > 0 else { return nil }
        if tokensPerSecond >= 10 {
            // `Int(exactly:)` 兜底越界值（正常投影远小于这个量级），不崩。
            guard let whole = Int(exactly: tokensPerSecond.rounded()) else { return nil }
            return String(whole)
        }
        let rounded = (tokensPerSecond * 10).rounded() / 10
        guard rounded > 0 else { return nil }
        if rounded == rounded.rounded() {
            guard let whole = Int(exactly: rounded) else { return nil }
            return String(whole)
        }
        return String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), rounded)
    }

    /// 从 `sessionStats` 投影取会话平均速度，单位固定 `tok/s`。
    /// 门槛：`decodeMs > 0 && decodeTokens > 0` 且结果有限；否则整段不显示
    /// （AC-04/DEC-12：不显示 0、NaN、占位符）。
    static func speedSegment(fromSessionStats stats: JSONValue?) -> String? {
        guard let object = stats?.objectValue,
              let decodeMs = object["decodeMs"]?.doubleValue,
              let decodeTokens = object["decodeTokens"]?.doubleValue,
              decodeMs > 0,
              decodeTokens > 0 else { return nil }
        let tokensPerSecond = decodeTokens / (decodeMs / 1_000)
        guard let number = speedNumberText(tokensPerSecond: tokensPerSecond) else { return nil }
        return number + " tok/s"
    }

    // MARK: - 余额（AC-06/AC-07/AC-08）

    /// 桌面 `formatBalance` 的逐字移植
    /// （`dsh-client-ui-settings-account/src/client/formatBalance.ts`）：
    /// - 0 → `<symbol>0.00`（负数零也按 0 处理）；
    /// - 负数 → `-<symbol>` +（大于 -0.01 时 `0.01`，否则绝对值 toFixed(2) 半进位）；
    /// - `0 < 金额 < 0.01` → `<symbol>0.01`；
    /// - 其余向下取整到分 + 千分位。
    ///
    /// 币种：`CNY → ¥`、`USD → $`；其它币种用三位代码 + 空格（如 `EUR 12.34`）。
    /// 无法解析的金额返回 nil（调用方隐藏该钱包，不显示错误数值）。
    static func balanceText(amount: String, currency: String) -> String? {
        guard let prefix = currencyPrefix(currency), let value = DecimalAmount(amount) else { return nil }
        if value.isZero { return prefix + "0.00" }
        if value.isNegative {
            if value.magnitudeLessThanOneCent { return "-" + prefix + "0.01" }
            return "-" + prefix + value.roundedHalfUp(fractionCount: 2)
        }
        if value.magnitudeLessThanOneCent { return "<" + prefix + "0.01" }
        return prefix + value.truncatedDown(fractionCount: 2)
    }

    /// `CNY → ¥`、`USD → $`，其它币种保留三位代码并在金额前留一个空格
    /// （AC-06/S-04；宿主当前只会返回 CNY/USD，代码分支为验收防御）。
    static func currencyPrefix(_ currency: String) -> String? {
        let code = currency.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !code.isEmpty else { return nil }
        switch code {
        case "CNY": return "¥"
        case "USD": return "$"
        default: return code + " "
        }
    }

    /// 只取充值钱包（`value[]`）并按宿主返回顺序格式化；赠金
    /// `bonusWallets` 不显示（DEC-03）。未登录 / 失败 / 空钱包 → `[]`（整段隐藏）。
    static func balanceSegments(fromBalance balance: JSONValue?) -> [String] {
        guard let object = balance?.objectValue,
              object["status"]?.stringValue == "ready",
              let wallets = object["value"]?.arrayValue else { return [] }
        return wallets.compactMap { wallet in
            guard let fields = wallet.objectValue,
                  let currency = fields["currency"]?.stringValue,
                  let amount = fields["balance"]?.stringValue else { return nil }
            return balanceText(amount: amount, currency: currency)
        }
    }

    /// `getState` 结果是否代表已存官方账号凭据；API Key / 未登录 → 隐藏余额（AC-08）。
    static func accountHasStoredCredential(_ state: JSONValue?) -> Bool {
        state?["status"]?.stringValue == "credential-stored"
    }

    /// `account/getBalance` 的 `client` 参数（`AccountClientMetadata`）：
    /// version / locale / 东经为正的时区秒偏移。
    static func accountClientMetadata(version: String, locale: String, timeZone: TimeZone) -> [String: JSONValue] {
        [
            "version": .string(version),
            "locale": .string(locale),
            "timezoneOffsetSeconds": .int(Int64(timeZone.secondsFromGMT())),
        ]
    }

    // MARK: - 行合成（AC-01）

    /// 头部第二行的指标尾段（不含 Mac 名与首个分隔符）：
    /// `"42 tok/s · ¥12.34"`；无任何数据返回 nil（行内只剩 Mac 名，AC-04）。
    static func detailText(speedSegment: String?, balanceSegments: [String]) -> String? {
        var segments: [String] = []
        if let speedSegment, !speedSegment.isEmpty { segments.append(speedSegment) }
        segments.append(contentsOf: balanceSegments.filter { !$0.isEmpty })
        return segments.isEmpty ? nil : segments.joined(separator: " · ")
    }

    // MARK: - 十进制金额（等价桌面 big.js 的最小子集）

    /// 钱包金额是十进制字符串（`AccountWallet.balance`），用字符串解析避免
    /// `Double` 在分位上的二进制误差（桌面用 big.js 精确十进制）。
    private struct DecimalAmount {
        private let negativeSign: Bool
        private let integerDigits: String
        private let fractionDigits: String

        init?(_ raw: String) {
            var body = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return nil }
            var negative = false
            if body.hasPrefix("-") {
                negative = true
                body.removeFirst()
            } else if body.hasPrefix("+") {
                body.removeFirst()
            }
            let parts = body.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 1 || parts.count == 2 else { return nil }
            let integer = String(parts[0])
            let fraction = parts.count == 2 ? String(parts[1]) : ""
            guard !integer.isEmpty || !fraction.isEmpty else { return nil }
            guard Self.isASCIIDigits(integer), Self.isASCIIDigits(fraction) else { return nil }
            self.negativeSign = negative
            self.integerDigits = integer.isEmpty ? "0" : integer
            self.fractionDigits = fraction
        }

        private static func isASCIIDigits(_ text: String) -> Bool {
            text.allSatisfy { $0.isASCII && $0.isNumber }
        }

        /// 所有数字位都是 0（`0`、`0.00`、`-0.0` 等价于桌面 `value.eq(0)`）。
        var isZero: Bool {
            (integerDigits + fractionDigits).allSatisfy { $0 == "0" }
        }

        var isNegative: Bool { negativeSign && !isZero }

        /// 绝对值是否严格小于 0.01。
        var magnitudeLessThanOneCent: Bool {
            guard normalizedInteger == "0" else { return false }
            var fraction = fractionDigits
            while fraction.count < 2 { fraction.append("0") }
            guard fraction.prefix(2) == "00" else { return false }
            return fraction.dropFirst(2).contains { $0 != "0" }
        }

        /// 去前导零；全零保持 `"0"`。
        private var normalizedInteger: String {
            let trimmed = integerDigits.drop(while: { $0 == "0" })
            return trimmed.isEmpty ? "0" : String(trimmed)
        }

        /// 向下取整到指定小数位（桌面 `Big.roundDown`）。
        func truncatedDown(fractionCount: Int) -> String {
            Self.grouped(normalizedInteger) + "." + paddedFraction(prefix: fractionCount)
        }

        /// 半进位到指定小数位（桌面负数分支 `abs().toFixed(2)`，big.js ROUND_HALF_UP）。
        func roundedHalfUp(fractionCount: Int) -> String {
            guard fractionDigits.count > fractionCount else {
                return truncatedDown(fractionCount: fractionCount)
            }
            let kept = Array(fractionDigits.prefix(fractionCount))
            let nextDigit = fractionDigits[fractionDigits.index(fractionDigits.startIndex, offsetBy: fractionCount)]
            var integer = normalizedInteger
            var digits = kept
            if nextDigit >= "5" {
                var carry = 1
                var index = digits.count - 1
                while index >= 0, carry > 0 {
                    let sum = Int(String(digits[index]))! + carry
                    digits[index] = Character(String(sum % 10))
                    carry = sum / 10
                    index -= 1
                }
                if carry > 0 {
                    integer = Self.increment(integer)
                }
            }
            let fraction = String(digits).padding(toLength: fractionCount, withPad: "0", startingAt: 0)
            return Self.grouped(integer) + "." + fraction
        }

        private func paddedFraction(prefix: Int) -> String {
            String(fractionDigits.prefix(prefix))
                .padding(toLength: prefix, withPad: "0", startingAt: 0)
        }

        /// 十进制整数字符串 +1（含进位，如 `999 → 1000`）。
        private static func increment(_ digits: String) -> String {
            var characters = Array(digits)
            var index = characters.count - 1
            while index >= 0 {
                if characters[index] == "9" {
                    characters[index] = "0"
                    index -= 1
                } else {
                    characters[index] = Character(String(Int(String(characters[index]))! + 1))
                    return String(characters)
                }
            }
            return "1" + String(characters)
        }

        /// 整数部分按三位加逗号（桌面 `addCommas`）。
        static func grouped(_ digits: String) -> String {
            guard digits.count > 3 else { return digits }
            var result = ""
            for (index, character) in digits.enumerated() {
                if index > 0, (digits.count - index) % 3 == 0 {
                    result.append(",")
                }
                result.append(character)
            }
            return result
        }
    }
}
