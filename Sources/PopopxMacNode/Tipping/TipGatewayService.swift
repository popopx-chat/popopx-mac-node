//
//  TipGatewayService.swift
//  PopopxMacNode — self-hosted tipping service: local order ledger, wallet
//  collection sync, background-friendly polling state machine, signed
//  receipts and the white-label control plane.
//
//  Everything lives under the local tip-gateway directory. Orders and config
//  are written through HardenedFileWrite (0600). Engine failures are surfaced
//  only as sanitized TipGatewayFailure messages; the engine credential never
//  leaves the vault/endpoint hand-off.
//

import Foundation

// MARK: - Serialization helpers

/// Small async mutex used to keep multi-step service operations (create,
/// poll, configure) from interleaving across actor suspension points.
final class TipAsyncMutex: @unchecked Sendable {
    private let condition = NSCondition()
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private func takeIfFree() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        if !locked {
            locked = true
            return true
        }
        return false
    }

    func acquire() async {
        if takeIfFree() { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var granted = false
            condition.lock()
            if !locked {
                locked = true
                granted = true
            } else {
                waiters.append(continuation)
            }
            condition.unlock()
            if granted { continuation.resume() }
        }
    }

    func release() {
        condition.lock()
        if waiters.isEmpty {
            locked = false
            condition.unlock()
            return
        }
        let next = waiters.removeFirst()
        condition.unlock()
        next.resume()
    }
}

/// Wake/sleep notifier for the background poller. The poller remembers the
/// generation it last observed; `notify()` bumps it and wakes every sleeper.
public final class TipPendingNotifier: @unchecked Sendable {
    private let condition = NSCondition()
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var generation: UInt64 = 0

    public init() {}

    public var currentGeneration: UInt64 {
        condition.lock()
        defer { condition.unlock() }
        return generation
    }

    public func notify() {
        condition.lock()
        generation &+= 1
        let pending = Array(waiters.values)
        waiters.removeAll()
        condition.unlock()
        for continuation in pending { continuation.resume() }
    }

    /// Suspends until a notification arrives after `observed` or the task is
    /// cancelled. Returns immediately if the generation has already moved.
    public func wait(since observed: UInt64) async {
        let id = UUID()
        let alreadyMoved: Bool = {
            condition.lock()
            defer { condition.unlock() }
            return generation != observed
        }()
        if alreadyMoved || Task.isCancelled { return }
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                var resumeNow = false
                self.condition.lock()
                if self.generation != observed || Task.isCancelled {
                    resumeNow = true
                } else {
                    self.waiters[id] = continuation
                }
                self.condition.unlock()
                if resumeNow { continuation.resume() }
            }
        }, onCancel: {
            self.condition.lock()
            let waiter = self.waiters.removeValue(forKey: id)
            self.condition.unlock()
            waiter?.resume()
        })
    }
}

// MARK: - Persisted ledger

public struct TipGatewayLedger: Codable, Sendable, Equatable {
    public var orders: [TipOrder]
    public var updatedAt: Date?

    public init(orders: [TipOrder] = [], updatedAt: Date? = nil) {
        self.orders = orders
        self.updatedAt = updatedAt
    }
}

// MARK: - Service

public actor TipGatewayService {
    public let paths: TipGatewayPaths
    public nonisolated let pendingNotifier = TipPendingNotifier()

    private let orchestrator: any TipGatewayOrchestrating
    private let engine: TipEngineClient
    private let signer: TipReceiptSigner
    private let clock: @Sendable () -> Date
    private let delivery: @Sendable (TipSettlementNotice) async -> Bool
    private let mutex = TipAsyncMutex()
    private var config: TipGatewayConfig?
    private var ledger: TipGatewayLedger?
    private var setupProgress: TipSetupProgress = .idle
    private var setupTask: Task<Void, Never>?

    public init(paths: TipGatewayPaths,
                orchestrator: any TipGatewayOrchestrating,
                engine: TipEngineClient,
                signer: TipReceiptSigner,
                clock: @escaping @Sendable () -> Date = { Date() },
                delivery: @escaping @Sendable (TipSettlementNotice) async -> Bool = { _ in true }) {
        self.paths = paths
        self.orchestrator = orchestrator
        self.engine = engine
        self.signer = signer
        self.clock = clock
        self.delivery = delivery
    }

    public nonisolated var receiptSignerPublicKey: String { signer.publicKeyBase64URL }

    // MARK: Local persistence

    private func normalizedConfigCoins(_ coins: [TipCoinConfig]) -> [TipCoinConfig] {
        TipCoin.allCases.map { coin in
            var entry = coins.first(where: { $0.coin == coin }) ?? TipCoinConfig(coin: coin)
            entry.autoCollect = true
            return entry
        }
    }

    private func loadedConfig() throws -> TipGatewayConfig {
        if let config { return config }
        let manager = FileManager.default
        guard manager.fileExists(atPath: paths.configFile.path) else {
            let fresh = TipGatewayConfig()
            config = fresh
            return fresh
        }
        do {
            let data = try Data(contentsOf: paths.configFile)
            var decoded = try TipJSON.decode(TipGatewayConfig.self, from: data)
            decoded.coins = normalizedConfigCoins(decoded.coins)
            config = decoded
            return decoded
        } catch {
            throw TipGatewayFailure.failed("收款设置暂时无法读取，请稍后重试 / the payment settings could not be read. Please try again.")
        }
    }

    private func loadedLedger() throws -> TipGatewayLedger {
        if let ledger { return ledger }
        let manager = FileManager.default
        guard manager.fileExists(atPath: paths.ledgerFile.path) else {
            let fresh = TipGatewayLedger()
            ledger = fresh
            return fresh
        }
        do {
            let data = try Data(contentsOf: paths.ledgerFile)
            let decoded = try TipJSON.decode(TipGatewayLedger.self, from: data)
            ledger = decoded
            return decoded
        } catch {
            throw TipGatewayFailure.failed("收款记录暂时无法读取，请稍后重试 / the payment records could not be read. Please try again.")
        }
    }

    private func persistConfig(_ value: TipGatewayConfig) throws {
        do {
            let data = try TipJSON.encode(value)
            try HardenedFileWrite.write(data, to: paths.configFile)
            config = value
        } catch {
            throw TipGatewayFailure.failed("收款设置暂时无法保存，请稍后重试 / the payment settings could not be saved. Please try again.")
        }
    }

    private func persistLedger(_ value: TipGatewayLedger) throws {
        do {
            let data = try TipJSON.encode(value)
            try HardenedFileWrite.write(data, to: paths.ledgerFile)
            ledger = value
        } catch {
            throw TipGatewayFailure.failed("收款记录暂时无法保存，请稍后重试 / the payment records could not be saved. Please try again.")
        }
    }

    private static func randomID(_ count: Int) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        let bytes = MeshCrypto.randomBytes(max(4, count))
        return String(bytes.map { alphabet[Int($0) % alphabet.count] })
    }

    // MARK: Read-only surfaces

    public func order(id: String) async throws -> TipOrder? {
        let clean = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 128 else { return nil }
        let current = try loadedLedger()
        return current.orders.first { $0.id == clean }
    }

    public func hasActivePendingOrders(now: Date? = nil) async -> Bool {
        let moment = now ?? clock()
        guard let current = try? loadedLedger() else { return false }
        return current.orders.contains { Self.isActive($0, now: moment) }
    }

    public func activePendingOrders(now: Date? = nil) async throws -> [TipOrder] {
        let moment = now ?? clock()
        return try loadedLedger().orders.filter { Self.isActive($0, now: moment) }
    }

    public func selfCheck(now: Date? = nil) async -> TipSelfCheckReport {
        let moment = now ?? clock()
        let currentConfig = (try? loadedConfig()) ?? TipGatewayConfig()
        let enabled = currentConfig.enabledCoins
        let status = await orchestrator.status()
        let masked = status.credentialMasked

        func offlineReport(_ detail: String, healthy: Bool = false) -> TipSelfCheckReport {
            let reports = enabled.map { TipCoinReadinessReport(coin: $0, readiness: .offline, detail: "暂时无法连接 / temporarily unavailable") }
            return TipSelfCheckReport(ok: false, engineHealthy: healthy, checkedAt: moment,
                                      coins: reports, detail: detail, credentialMasked: masked)
        }

        do {
            let health = try await engine.health()
            guard health.healthy else {
                return offlineReport("收款服务暂时不可用，请稍后重试 / the payment service is temporarily unavailable. Please try again shortly.")
            }
            let states = try await engine.coinStatuses()
            var byCoin: [TipCoin: TipEngineCoinStatus] = [:]
            for row in states {
                if let coin = TipCoin.parse(row.coin) { byCoin[coin] = row }
            }
            guard !enabled.isEmpty else {
                return TipSelfCheckReport(ok: false, engineHealthy: true, checkedAt: moment, coins: [],
                                          detail: "尚未选择收款币种 / no payment coin selected yet", credentialMasked: masked)
            }
            let reports: [TipCoinReadinessReport] = enabled.map { coin in
                guard let row = byCoin[coin] else {
                    return TipCoinReadinessReport(coin: coin, readiness: .offline,
                                                  detail: "正在等待收款通道响应 / waiting for the payment channel to respond")
                }
                let readiness = row.readiness
                let detail: String
                switch readiness {
                case .ready: detail = "收款通道已就绪 / payment channel ready"
                case .syncing: detail = "正在接通收款通道 / connecting the payment channel"
                case .offline: detail = "暂时无法连接 / temporarily unavailable"
                }
                return TipCoinReadinessReport(coin: coin, readiness: readiness, detail: detail)
            }
            let allReady = reports.allSatisfy { $0.readiness == .ready }
            let anyOffline = reports.contains { $0.readiness == .offline }
            let detail: String
            if allReady {
                detail = "全部收款通道已就绪 / all payment channels are ready"
            } else if anyOffline {
                detail = "部分收款通道暂时无法连接 / some payment channels are temporarily unavailable"
            } else {
                detail = "收款通道正在接通，请稍候 / payment channels are still connecting"
            }
            return TipSelfCheckReport(ok: allReady, engineHealthy: true, checkedAt: moment,
                                      coins: reports, detail: detail, credentialMasked: masked)
        } catch let failure as TipGatewayFailure {
            return offlineReport(failure.message)
        } catch {
            return offlineReport("收款服务暂时不可用，请稍后重试 / the payment service is temporarily unavailable. Please try again shortly.")
        }
    }

    private static func isActive(_ order: TipOrder, now: Date) -> Bool {
        (order.status == .unpaid || order.status == .partial) && order.expiresAt > now
    }

    private static func makeStats(orders: [TipOrder], now: Date) -> TipGatewayStats {
        var stats = TipGatewayStats()
        var totals: [TipCoin: TipAmount] = [:]
        for order in orders {
            switch order.status {
            case .paid:
                stats.totalPaidOrders += 1
                if order.deliveryStatus == .delivered { stats.deliveredReceipts += 1 }
                if let rawCoin = order.paidCoin, let coin = TipCoin.parse(rawCoin),
                   let amount = TipAmount(order.paidAmount ?? "", maxFractionDigits: coin.decimals), amount.isPositive {
                    let existing = totals[coin] ?? .zero
                    if let sum = existing.adding(amount) { totals[coin] = sum }
                }
            case .unpaid:
                if order.expiresAt > now { stats.pendingOrders += 1 }
            case .partial:
                if order.expiresAt > now { stats.partialOrders += 1 }
            case .expired:
                break
            }
        }
        stats.totalByCoin = TipCoin.allCases.compactMap { coin in
            guard let total = totals[coin], total.isPositive else { return nil }
            return TipCoinTotal(coin: coin, amount: total.description)
        }
        return stats
    }

    private static func recentRecords(_ orders: [TipOrder], limit: Int = 20) -> [TipGatewayRecord] {
        let sorted = orders.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id > rhs.id
        }
        return sorted.prefix(max(0, limit)).map { order in
            let coinText: String
            if let paidCoin = order.paidCoin {
                coinText = paidCoin
            } else {
                coinText = order.quotes.map(\.coin.rawValue).joined(separator: " / ")
            }
            let amount = order.paidAmount ?? order.requestedAmount
            let chainStatus: String
            if order.status == .paid {
                chainStatus = TipOrderStatus.paid.rawValue
            } else if order.quotes.contains(where: { $0.status == .partial }) {
                chainStatus = TipOrderStatus.partial.rawValue
            } else {
                chainStatus = order.status.rawValue
            }
            return TipGatewayRecord(
                orderID: order.id, createdAt: order.createdAt, paidAt: order.paidAt,
                coin: coinText, amount: amount, chainStatus: chainStatus,
                deliveryStatus: order.deliveryStatus.rawValue,
                receiptID: order.receiptID, memo: order.memo
            )
        }
    }

    public func snapshot(now: Date? = nil) async -> TipGatewaySnapshot {
        let moment = now ?? clock()
        let currentConfig = (try? loadedConfig()) ?? TipGatewayConfig()
        let currentLedger = (try? loadedLedger()) ?? TipGatewayLedger()
        let gateway = await orchestrator.status()
        let check = await selfCheck(now: moment)
        let stats = Self.makeStats(orders: currentLedger.orders, now: moment)
        let recent = Self.recentRecords(currentLedger.orders)
        return TipGatewaySnapshot(
            available: true,
            displayName: TipGatewayBrand.displayName,
            gateway: gateway,
            coins: currentConfig.coins,
            stats: stats,
            recent: recent,
            selfCheck: check,
            setup: setupProgress,
            updatedAt: currentLedger.updatedAt ?? currentConfig.updatedAt
        )
    }

    // MARK: Coin selection & wallet collection sync

    public func setCoins(_ coins: [TipCoin]) async throws -> TipGatewayStatus {
        await mutex.acquire()
        defer { mutex.release() }
        let normalized = TipCoin.allCases.filter { coins.contains($0) }
        guard !normalized.isEmpty else {
            throw TipGatewayFailure.invalid("请至少选择一种收款币种 / choose at least one coin")
        }
        var current = try loadedConfig()
        current.coins = normalizedConfigCoins(current.coins)
        for index in current.coins.indices {
            current.coins[index].enabled = normalized.contains(current.coins[index].coin)
            current.coins[index].autoCollect = true
        }
        let allReady = normalized.allSatisfy { coin in
            guard let entry = current.coins.first(where: { $0.coin == coin }) else { return false }
            return entry.isConfigured
        }
        current.configured = current.configured && allReady
        current.updatedAt = clock()
        let status = try await orchestrator.reconcile(coins: normalized)
        try persistConfig(current)
        return status
    }

    public func configureWallets(_ wallets: [TipWalletInput]) async throws -> TipGatewayConfig {
        await mutex.acquire()
        defer { mutex.release() }
        var current = try loadedConfig()
        current.coins = normalizedConfigCoins(current.coins)
        let enabled = current.enabledCoins
        guard !enabled.isEmpty else {
            throw TipGatewayFailure.invalid("请先选择至少一种收款币种 / choose at least one coin first")
        }
        var byCoin: [TipCoin: TipWalletInput] = [:]
        for input in wallets {
            guard let coin = TipCoin.parse(input.coin) else {
                throw TipGatewayFailure.invalid("暂不支持该收款币种 / this coin is not supported")
            }
            guard enabled.contains(coin) else {
                throw TipGatewayFailure.invalid("请先勾选该币种 / enable this coin first")
            }
            guard byCoin[coin] == nil else {
                throw TipGatewayFailure.invalid("同一币种只需填写一次 / enter each coin only once")
            }
            let address = input.address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard coin.validateAddress(address) else {
                throw TipGatewayFailure.invalid("钱包地址格式不正确，请检查后重试 / the wallet address is not valid. Please check and try again.")
            }
            let rawLimit = input.limit.trimmingCharacters(in: .whitespacesAndNewlines)
            let limitText = rawLimit.isEmpty ? coin.defaultAutoCollectLimit : rawLimit
            guard let limit = TipAmount(limitText, maxFractionDigits: coin.decimals), limit.isPositive else {
                throw TipGatewayFailure.invalid("自动转入金额设置不正确，请检查后重试 / the auto-transfer amount is not valid. Please check and try again.")
            }
            // `input.autoCollect` is intentionally ignored: collection is always forced on.
            byCoin[coin] = TipWalletInput(coin: coin.rawValue, address: address, limit: limit.description, autoCollect: true)
        }
        for coin in enabled where byCoin[coin] == nil {
            throw TipGatewayFailure.invalid("请为每种已选币种填写收款钱包地址 / enter a wallet address for every selected coin")
        }
        for coin in enabled {
            guard let input = byCoin[coin] else { continue }
            _ = try await engine.syncWallet(coin: coin, address: input.address, limit: input.limit)
        }
        let status = try await orchestrator.reconcile(coins: enabled)
        _ = status
        for index in current.coins.indices {
            let coin = current.coins[index].coin
            current.coins[index].enabled = enabled.contains(coin)
            current.coins[index].autoCollect = true
            if let input = byCoin[coin] {
                current.coins[index].address = input.address
                current.coins[index].limit = input.limit
            }
        }
        current.configured = true
        current.updatedAt = clock()
        try persistConfig(current)
        return current
    }

    // MARK: Order creation

    public func createOrder(_ request: TipOrderRequest,
                            payer: String = "",
                            originServiceID: String = "",
                            originCommandID: String? = nil,
                            now: Date? = nil) async throws -> TipOrder {
        await mutex.acquire()
        defer { mutex.release() }
        let moment = now ?? clock()
        let currentConfig = try loadedConfig()
        let enabledConfigured = currentConfig.coins.filter { $0.enabled && $0.isConfigured }.map(\.coin)
        guard currentConfig.configured, !enabledConfigured.isEmpty else {
            throw TipGatewayFailure.refused("请先完成「设置我的收款钱包」 / set up your receiving wallet first")
        }
        var selected = enabledConfigured
        if let requested = request.coins {
            guard let parsed = TipCoin.parseList(requested), !parsed.isEmpty else {
                throw TipGatewayFailure.invalid("收款币种设置不正确，请检查后重试 / the coin selection is not valid. Please check and try again.")
            }
            selected = TipCoin.allCases.filter { parsed.contains($0) && enabledConfigured.contains($0) }
            guard !selected.isEmpty else {
                throw TipGatewayFailure.invalid("所选币种暂未开启收款 / none of the selected coins is enabled")
            }
        }
        let minDecimals = selected.map(\.decimals).min() ?? 8
        guard let amount = TipAmount(request.amount, maxFractionDigits: minDecimals), amount.isPositive else {
            throw TipGatewayFailure.invalid("打赏金额不正确，请检查后重试 / the tip amount is not valid. Please check and try again.")
        }
        let expiry = request.expiresInSeconds ?? 900
        guard expiry >= 60, expiry <= 3600 else {
            throw TipGatewayFailure.invalid("支付有效期需在 1 到 60 分钟之间 / the payment window must be between 1 and 60 minutes")
        }
        let memo = String((request.memo ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(140))
        let expiresAt = moment.addingTimeInterval(TimeInterval(expiry))
        let orderID = "tip-" + Self.randomID(10)

        var quotes: [TipQuote] = []
        for coin in selected {
            let invoice = try await engine.createInvoice(orderID: orderID, coin: coin,
                                                         amount: amount.description, expiresAt: expiresAt)
            quotes.append(TipQuote(coin: coin, address: invoice.address,
                                   amountDue: invoice.amountDue,
                                   engineInvoiceID: invoice.engineInvoiceID, updatedAt: moment))
        }
        let order = TipOrder(
            id: orderID, createdAt: moment, expiresAt: expiresAt, memo: memo,
            requestedAmount: amount.description, payer: payer,
            originServiceID: originServiceID, originCommandID: originCommandID,
            status: .unpaid, quotes: quotes, paidCoin: nil, paidAmount: nil,
            paidAt: nil, receiptID: nil, receipt: nil, deliveryStatus: .none
        )
        var current = try loadedLedger()
        current.orders.append(order)
        current.updatedAt = moment
        try persistLedger(current)
        pendingNotifier.notify()
        return order
    }

    // MARK: Polling state machine

    public func pollOnce(now: Date? = nil) async throws -> TipPollReport {
        await mutex.acquire()
        defer { mutex.release() }
        let moment = now ?? clock()
        var current = try loadedLedger()
        var report = TipPollReport()
        var changed = false

        // Expire overdue pending orders first so no engine call is needed.
        for index in current.orders.indices {
            let order = current.orders[index]
            guard order.status == .unpaid || order.status == .partial else { continue }
            guard order.expiresAt <= moment else { continue }
            guard let next = TipOrderStatus.transition(from: order.status, to: .expired) else { continue }
            let from = order.status
            current.orders[index].status = next
            for quoteIndex in current.orders[index].quotes.indices {
                let quoteStatus = current.orders[index].quotes[quoteIndex].status
                if quoteStatus == .unpaid || quoteStatus == .partial {
                    current.orders[index].quotes[quoteIndex].status = .expired
                    current.orders[index].quotes[quoteIndex].updatedAt = moment
                }
            }
            report.expiredOrders += 1
            report.transitions.append(TipScheduleReport(orderID: order.id, from: from, to: next))
            changed = true
        }

        let activeIndices = current.orders.indices.filter { Self.isActive(current.orders[$0], now: moment) }
        report.activeOrders = activeIndices.count
        if activeIndices.isEmpty {
            if changed {
                current.updatedAt = moment
                try persistLedger(current)
            }
            report.slept = true
            return report
        }
        report.slept = false

        var pendingDeliveries: [(orderIndex: Int, receiptID: String)] = []

        for index in activeIndices {
            var order = current.orders[index]
            var orderDirty = false
            var settled = false

            for quoteIndex in order.quotes.indices {
                let quote = order.quotes[quoteIndex]
                guard quote.status == .unpaid || quote.status == .partial else { continue }
                report.checkedQuotes += 1
                let engineState: TipEngineInvoiceState
                do {
                    engineState = try await engine.invoiceStatus(engineInvoiceID: quote.engineInvoiceID, coin: quote.coin)
                } catch {
                    report.errors += 1
                    continue
                }
                guard let due = TipAmount(quote.amountDue, maxFractionDigits: quote.coin.decimals), due.isPositive else {
                    continue
                }
                let reportedPaid = TipAmount(engineState.amountPaid)
                let reportedPositive = (reportedPaid?.isPositive ?? false)
                let existingPaid = TipAmount(quote.amountPaid) ?? .zero
                let displayPaid: TipAmount = {
                    guard let reportedPaid, reportedPaid > existingPaid else { return existingPaid }
                    return reportedPaid
                }()

                if engineState.status == .paid {
                    // Strict settlement gate: PAID status AND exact paid >= due.
                    guard let reportedPaid, reportedPositive, reportedPaid >= due else {
                        if let reportedPaid, reportedPositive, reportedPaid < due {
                            if let nextQuote = TipOrderStatus.transition(from: quote.status, to: .partial) {
                                order.quotes[quoteIndex].status = nextQuote
                            }
                            order.quotes[quoteIndex].amountPaid = displayPaid.description
                            order.quotes[quoteIndex].updatedAt = moment
                            orderDirty = true
                            if order.status == .unpaid, let nextOrder = TipOrderStatus.transition(from: order.status, to: .partial) {
                                order.status = nextOrder
                                report.transitions.append(TipScheduleReport(orderID: order.id, from: .unpaid, to: nextOrder,
                                                                            coin: quote.coin.rawValue, amount: displayPaid.description))
                            }
                        }
                        continue
                    }
                    let fromOrder = order.status
                    guard let nextOrder = TipOrderStatus.transition(from: fromOrder, to: .paid) else { continue }
                    order.quotes[quoteIndex].status = .paid
                    order.quotes[quoteIndex].amountPaid = displayPaid.description
                    order.quotes[quoteIndex].updatedAt = moment
                    order.status = nextOrder
                    order.paidCoin = quote.coin.rawValue
                    order.paidAmount = reportedPaid.description
                    order.paidAt = moment
                    let receiptID = "rcpt-" + Self.randomID(10)
                    let receipt = signer.makeReceipt(
                        receiptID: receiptID, orderID: order.id, coin: quote.coin.rawValue,
                        amountDue: quote.amountDue, amountPaid: reportedPaid.description,
                        address: quote.address, paidAt: moment
                    )
                    order.receiptID = receiptID
                    order.receipt = receipt
                    order.deliveryStatus = .pending
                    report.transitions.append(TipScheduleReport(orderID: order.id, from: fromOrder, to: nextOrder,
                                                                coin: quote.coin.rawValue, amount: reportedPaid.description))
                    pendingDeliveries.append((index, receiptID))
                    orderDirty = true
                    settled = true
                    break
                } else if engineState.status == .expired {
                    guard let nextQuote = TipOrderStatus.transition(from: quote.status, to: .expired) else { continue }
                    if nextQuote != quote.status {
                        order.quotes[quoteIndex].status = nextQuote
                        order.quotes[quoteIndex].updatedAt = moment
                        orderDirty = true
                    }
                    if order.quotes.allSatisfy({ $0.status == .expired }) {
                        if let nextOrder = TipOrderStatus.transition(from: order.status, to: .expired) {
                            let fromOrder = order.status
                            order.status = nextOrder
                            report.transitions.append(TipScheduleReport(orderID: order.id, from: fromOrder, to: nextOrder))
                        }
                    }
                } else {
                    // UNPAID / PARTIAL / UNKNOWN: only advance on observed funds.
                    if reportedPositive && reportedPaid! < due {
                        if let nextQuote = TipOrderStatus.transition(from: quote.status, to: .partial) {
                            order.quotes[quoteIndex].status = nextQuote
                        }
                        order.quotes[quoteIndex].amountPaid = displayPaid.description
                        order.quotes[quoteIndex].updatedAt = moment
                        orderDirty = true
                        if order.status == .unpaid, let nextOrder = TipOrderStatus.transition(from: order.status, to: .partial) {
                            order.status = nextOrder
                            report.transitions.append(TipScheduleReport(orderID: order.id, from: .unpaid, to: nextOrder,
                                                                        coin: quote.coin.rawValue, amount: displayPaid.description))
                        }
                    } else if engineState.status == .partial && reportedPositive {
                        if let nextQuote = TipOrderStatus.transition(from: quote.status, to: .partial) {
                            order.quotes[quoteIndex].status = nextQuote
                        }
                        order.quotes[quoteIndex].amountPaid = displayPaid.description
                        order.quotes[quoteIndex].updatedAt = moment
                        orderDirty = true
                    }
                }
            }

            if orderDirty || settled {
                current.orders[index] = order
                changed = true
            }
        }

        // Persist paid state (with delivery pending) before the SMP side effect
        // so a crash cannot lose the receipt or double-mint it.
        if changed {
            current.updatedAt = moment
            try persistLedger(current)
        }

        for item in pendingDeliveries {
            var order = current.orders[item.orderIndex]
            guard order.status == .paid, order.deliveryStatus == .pending,
                  order.receiptID == item.receiptID, let receipt = order.receipt else { continue }
            let delivered = await delivery(TipSettlementNotice(order: order, receipt: receipt))
            order.deliveryStatus = delivered ? .delivered : .failed
            current.orders[item.orderIndex] = order
            current.updatedAt = clock()
            try persistLedger(current)
            report.settlements.append(TipSettlementReport(
                orderID: order.id, receiptID: receipt.receiptID,
                coin: receipt.coin, amountPaid: receipt.amountPaid, delivered: delivered
            ))
        }
        return report
    }

    // MARK: Manual collection

    public func manualCollect(coin: String? = nil, now: Date? = nil) async throws -> TipCollectReport {
        _ = now
        let current = try loadedConfig()
        let enabled = current.coins.filter { $0.enabled && $0.isConfigured }
        guard !enabled.isEmpty else {
            throw TipGatewayFailure.refused("请先完成「设置我的收款钱包」 / set up your receiving wallet first")
        }
        let targets: [TipCoinConfig]
        if let raw = coin?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            guard let parsed = TipCoin.parse(raw) else {
                throw TipGatewayFailure.invalid("暂不支持该收款币种 / this coin is not supported")
            }
            guard let entry = enabled.first(where: { $0.coin == parsed }) else {
                throw TipGatewayFailure.invalid("该币种暂未开启收款 / this coin is not enabled for payments")
            }
            targets = [entry]
        } else {
            targets = enabled
        }
        var rows: [TipCollectRow] = []
        for entry in targets {
            do {
                try await engine.collect(coin: entry.coin)
                rows.append(TipCollectRow(coin: entry.coin, ok: true, detail: "提现已提交，款项将自动转入您的钱包 / withdrawal submitted; funds will be transferred to your wallet automatically"))
            } catch let failure as TipGatewayFailure {
                rows.append(TipCollectRow(coin: entry.coin, ok: false, detail: failure.message))
            } catch {
                rows.append(TipCollectRow(coin: entry.coin, ok: false, detail: "提现暂时未能完成，请稍后重试 / the withdrawal could not be completed. Please try again."))
            }
        }
        let allOK = rows.allSatisfy(\.ok)
        return TipCollectReport(
            ok: allOK, rows: rows,
            detail: allOK
                ? "提现申请已提交，款项将自动转入您的钱包 / withdrawal requested; funds will be transferred to your wallet automatically"
                : "部分币种的提现暂时未能完成，请稍后重试 / some withdrawals could not be completed. Please try again."
        )
    }

    // MARK: One-click activation & wallet setup

    private func beginOneClickSetup() async -> TipSetupProgress {
        if setupTask != nil, setupProgress.active { return setupProgress }
        let scan = await orchestrator.scanRuntimes()
        let progress = TipSetupProgress(
            active: true,
            phase: .preparing,
            step: 1,
            totalSteps: 3,
            requiresAdminAuthorization: TipDependencyInstaller.requiresAdminAuthorization(scan: scan),
            detail: "正在准备安全收款环境… / preparing the secure payment environment…",
            updatedAt: clock()
        )
        setupProgress = progress
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runOneClickSetup()
        }
        setupTask = task
        return progress
    }

    private func runOneClickSetup() async {
        defer { setupTask = nil }
        do {
            _ = try await orchestrator.prepareRuntime()
            setupProgress = TipSetupProgress(
                active: true,
                phase: .activating,
                step: 2,
                totalSteps: 3,
                requiresAdminAuthorization: false,
                detail: "正在激活收款通道… / activating your payment channel…",
                updatedAt: clock()
            )
            let existing = (try? loadedConfig()) ?? TipGatewayConfig()
            let chosen = existing.enabledCoins.isEmpty ? TipCoin.allCases : TipCoin.allCases.filter { existing.enabledCoins.contains($0) }
            let gateway = await orchestrator.status()
            if !gateway.initialized {
                _ = try await initializeGateway(coins: chosen)
            } else if !gateway.running {
                _ = try await orchestrator.start()
            }
            let finalStatus = await orchestrator.status()
            guard finalStatus.initialized, finalStatus.running else {
                throw TipGatewayFailure.unavailable(
                    "安全收款环境暂时未能就绪，请稍后重试 / the secure payment environment is not ready yet. Please try again.")
            }
            setupProgress = TipSetupProgress(
                active: false,
                phase: .ready,
                step: 3,
                totalSteps: 3,
                requiresAdminAuthorization: false,
                detail: "安全收款环境已就绪 / the secure payment environment is ready",
                updatedAt: clock()
            )
        } catch {
            let message: String
            if let failure = error as? TipGatewayFailure {
                message = failure.message
            } else {
                message = "安全收款环境暂时未能就绪，请稍后重试 / the secure payment environment is not ready yet. Please try again."
            }
            setupProgress = TipSetupProgress(
                active: false,
                phase: .failed,
                step: setupProgress.step,
                totalSteps: 3,
                requiresAdminAuthorization: false,
                detail: message,
                updatedAt: clock()
            )
        }
    }

    public func saveAndStart(_ wallets: [TipWalletInput]) async throws -> TipGatewayConfig {
        await mutex.acquire()
        defer { mutex.release() }
        guard !wallets.isEmpty else {
            throw TipGatewayFailure.invalid("请至少选择一种收款币种并填写钱包地址 / choose at least one coin and enter a wallet address")
        }
        let gateway = await orchestrator.status()
        guard gateway.initialized, gateway.running else {
            throw TipGatewayFailure.refused("请先完成第 1 步「一键开启收款」 / complete step 1 first to turn on payments")
        }
        var current = try loadedConfig()
        current.coins = normalizedConfigCoins(current.coins)
        var entries: [(coin: TipCoin, address: String, limit: TipAmount)] = []
        var seen = Set<TipCoin>()
        for input in wallets {
            guard let coin = TipCoin.parse(input.coin) else {
                throw TipGatewayFailure.invalid("暂不支持该收款币种 / this coin is not supported")
            }
            guard seen.insert(coin).inserted else {
                throw TipGatewayFailure.invalid("同一币种只需填写一次 / enter each coin only once")
            }
            let address = input.address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard coin.validateAddress(address) else {
                throw TipGatewayFailure.invalid("钱包地址格式不正确，请检查后重试 / the wallet address is not valid. Please check and try again.")
            }
            let rawLimit = input.limit.trimmingCharacters(in: .whitespacesAndNewlines)
            let limitText = rawLimit.isEmpty ? coin.defaultAutoCollectLimit : rawLimit
            guard let limit = TipAmount(limitText, maxFractionDigits: coin.decimals), limit.isPositive else {
                throw TipGatewayFailure.invalid("自动转入金额设置不正确，请检查后重试 / the auto-transfer amount is not valid. Please check and try again.")
            }
            entries.append((coin, address, limit))
        }
        for entry in entries {
            _ = try await engine.syncWallet(coin: entry.coin, address: entry.address, limit: entry.limit.description)
        }
        let coins = TipCoin.allCases.filter { coin in entries.contains(where: { $0.coin == coin }) }
        _ = try await orchestrator.reconcile(coins: coins)
        for index in current.coins.indices {
            let coin = current.coins[index].coin
            current.coins[index].autoCollect = true
            if let entry = entries.first(where: { $0.coin == coin }) {
                current.coins[index].enabled = true
                current.coins[index].address = entry.address
                current.coins[index].limit = entry.limit.description
            } else {
                current.coins[index].enabled = false
            }
        }
        current.configured = true
        current.updatedAt = clock()
        try persistConfig(current)
        return current
    }

    // MARK: Control plane

    private func initializeGateway(coins: [TipCoin]) async throws -> TipGatewayStatus {
        await mutex.acquire()
        defer { mutex.release() }
        let normalized = TipCoin.allCases.filter { coins.contains($0) }
        guard !normalized.isEmpty else {
            throw TipGatewayFailure.invalid("请至少选择一种收款币种 / choose at least one coin")
        }
        let status = try await orchestrator.initialize(coins: normalized)
        var current = try loadedConfig()
        current.coins = normalizedConfigCoins(current.coins)
        for index in current.coins.indices {
            current.coins[index].enabled = normalized.contains(current.coins[index].coin)
            current.coins[index].autoCollect = true
        }
        current.configured = false
        current.updatedAt = clock()
        try persistConfig(current)
        return status
    }

    private func report(verb: String, detail: String,
                        snapshot: TipGatewaySnapshot? = nil,
                        runtimeScan: TipRuntimeScan? = nil,
                        selfCheck: TipSelfCheckReport? = nil,
                        order: TipOrder? = nil,
                        collect: TipCollectReport? = nil,
                        poll: TipPollReport? = nil) -> TipGatewayControlReport {
        TipGatewayControlReport(
            ok: true, verb: verb, outcome: "ok", detail: detail,
            snapshot: snapshot, runtimeScan: runtimeScan, selfCheck: selfCheck,
            order: order, card: order?.card, collect: collect, poll: poll
        )
    }

    private func requestedCoins(_ raw: [String]?, fallback: [TipCoin]) throws -> [TipCoin] {
        guard let raw else { return fallback }
        guard let parsed = TipCoin.parseList(raw), !parsed.isEmpty else {
            throw TipGatewayFailure.invalid("收款币种设置不正确，请检查后重试 / the coin selection is not valid. Please check and try again.")
        }
        return parsed
    }

    public func control(_ request: TipGatewayControlRequest) async throws -> TipGatewayControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch verb {
        case "status", "snapshot":
            let snap = await snapshot()
            return report(verb: verb, detail: "收款状态已更新 / payment status refreshed", snapshot: snap)
        case "one_click_enable", "one_click", "quick_start":
            _ = await beginOneClickSetup()
            let snap = await snapshot()
            let detail = snap.setup?.phase == .ready
                ? "安全收款环境已就绪 / the secure payment environment is ready"
                : "正在开启收款 / turning on payments"
            return report(verb: verb, detail: detail, snapshot: snap)
        case "save_and_start", "save_wallets_and_start":
            guard let wallets = request.wallets, !wallets.isEmpty else {
                throw TipGatewayFailure.invalid("请至少选择一种收款币种并填写钱包地址 / choose at least one coin and enter a wallet address")
            }
            _ = try await saveAndStart(wallets)
            let snap = await snapshot()
            return report(verb: verb, detail: "收款钱包已保存，开始收款 / wallet saved and tips are on", snapshot: snap)
        case "scan_runtimes", "scan":
            let scan = await orchestrator.scanRuntimes()
            let snap = await snapshot()
            let detail = scan.available
                ? "已检测到可用的安全收款环境 / secure payment environment found"
                : "暂未检测到可用的安全收款环境 / no secure payment environment found yet"
            return report(verb: verb, detail: detail, snapshot: snap, runtimeScan: scan)
        case "initialize", "init":
            let currentEnabled = (try? loadedConfig())?.enabledCoins ?? []
            let coins = try requestedCoins(request.coins, fallback: currentEnabled.isEmpty ? TipCoin.allCases : currentEnabled)
            _ = try await initializeGateway(coins: coins)
            let snap = await snapshot()
            return report(verb: verb, detail: "安全收款环境已开启 / payment environment is on", snapshot: snap)
        case "start":
            _ = try await orchestrator.start()
            let snap = await snapshot()
            return report(verb: verb, detail: "收款已恢复 / payments resumed", snapshot: snap)
        case "stop":
            _ = try await orchestrator.stop()
            let snap = await snapshot()
            return report(verb: verb, detail: "收款已暂停 / payments paused", snapshot: snap)
        case "restart":
            _ = try await orchestrator.restart()
            let snap = await snapshot()
            return report(verb: verb, detail: "收款已重新开启 / payments restarted", snapshot: snap)
        case "set_coins":
            guard let raw = request.coins, let parsed = TipCoin.parseList(raw), !parsed.isEmpty else {
                throw TipGatewayFailure.invalid("请至少选择一种收款币种 / choose at least one coin")
            }
            _ = try await setCoins(parsed)
            let snap = await snapshot()
            return report(verb: verb, detail: "收款币种已更新 / payment coins updated", snapshot: snap)
        case "configure_wallets", "sync_wallets":
            guard let wallets = request.wallets, !wallets.isEmpty else {
                throw TipGatewayFailure.invalid("请选择收款币种并填写钱包地址 / choose a coin and enter a wallet address")
            }
            _ = try await configureWallets(wallets)
            let snap = await snapshot()
            return report(verb: verb, detail: "收款钱包已保存，自动转入已开启 / wallet saved with auto-transfer enabled", snapshot: snap)
        case "self_check", "self-check", "check":
            let check = await selfCheck()
            let snap = await snapshot()
            return report(verb: verb, detail: check.detail, snapshot: snap, selfCheck: check)
        case "manual_collect", "collect":
            let collect = try await manualCollect(coin: request.coin)
            let snap = await snapshot()
            return report(verb: verb, detail: collect.detail, snapshot: snap, collect: collect)
        case "create_order", "create_invoice", "invoice":
            guard let amount = request.amount else {
                throw TipGatewayFailure.invalid("请填写打赏金额 / enter the tip amount")
            }
            let orderRequest = TipOrderRequest(amount: amount, memo: request.memo,
                                               expiresInSeconds: request.expiresInSeconds,
                                               coins: request.coins)
            let order = try await createOrder(orderRequest, payer: request.payer ?? "console",
                                              originServiceID: "console", originCommandID: nil)
            let snap = await snapshot()
            return report(verb: verb, detail: "收款订单已创建 / payment order created", snapshot: snap, order: order)
        case "order_status", "order":
            guard let orderID = request.orderId, let found = try await order(id: orderID) else {
                throw TipGatewayFailure.notFound("未找到该笔收款记录 / payment record not found")
            }
            let snap = await snapshot()
            return report(verb: verb, detail: "收款记录已更新 / payment record refreshed", snapshot: snap, order: found)
        case "poll":
            let poll = try await pollOnce()
            let snap = await snapshot()
            let detail = poll.slept
                ? "暂无待支付的收款订单 / no payments awaiting payment right now"
                : "最新到账已同步 / latest payments synced"
            return report(verb: verb, detail: detail, snapshot: snap, poll: poll)
        default:
            throw TipGatewayFailure.invalid("暂不支持该操作 / this action is not supported")
        }
    }
}
