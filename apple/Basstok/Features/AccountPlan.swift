import StoreKit
import SwiftUI
import UIKit

// The signed public 1.0 export carries this
// offer selection. Engine still owns entitlement and carrier admission.
enum BasstokDistribution {
    static let includesPaidOffer: Bool = {
        return Bundle.main.object(forInfoDictionaryKey: "BasstokPublicFreeRelease") as? Bool != true
    }()
}


struct AccountPlanView: View {
    var embedded = false
    private enum PurchaseFailure: Error { case anotherAccount }
    private struct Offer {
        let product: Product
        let token: UUID
        let authorizationID: UUID
    }
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @State private var plan: AccountPlan?
    @State private var planScope: PersonalPresentation.Scope?
    @State private var product: Product?
    @State private var operation: Task<Void, Never>?
    @State private var operationID = UUID()
    @State private var notice: String?
    @State private var showsSubscriptions = false
    @State private var showsPlan = false
    @State private var offer: Offer?
    @State private var confirmingPurchase = false
    @State private var credit: CallingCredit?
    @State private var creditScope: PersonalPresentation.Scope?
    @State private var creditProduct: Product?
    @State private var creditNotice: String?
    @State private var creditNeedsRefresh = false
    @State private var confirmingCredit = false
    @State private var refreshCreditAfterOperation = false

    private var presentedPlan: AccountPlan? {
        guard !state.accountPresentationUnavailable, !state.accountAddressUnavailable else { return nil }
        return (planScope == state.personalPresentationScope ? plan : nil) ??
            state.personalPresentation.accountPlan(scope: state.personalPresentationScope)
    }

    private var presentedCredit: CallingCredit? {
        guard creditScope == state.personalPresentationScope, state.isAuthenticated,
              !state.accountPresentationUnavailable, !state.accountAddressUnavailable else { return nil }
        return credit
    }

    private var content: some View {
        Group {
            if embedded { summaryRows }
            else { planContent }
        }
    }

    var body: some View {
        content
        .sheet(isPresented: $showsPlan) {
            if offer != nil {
                // StoreKit supplies the complete offer and its own Close.
                planContent
            } else {
                NavigationStack {
                    planContent
                        .toolbar { ToolbarItem(placement: .confirmationAction) {
                            Button(localized("Done")) { showsPlan = false }
                                .accessibilityIdentifier("plan-close")
                        } }
                }
            }
        }
        .onChange(of: state.sessionAuthorizationContextID) {
            offer = nil; showsPlan = false; showsSubscriptions = false
            clearCredit()
        }
        .onChange(of: state.personalPresentationScope) {
            operationID = UUID(); operation?.cancel(); operation = nil
            plan = nil; planScope = nil; product = nil; offer = nil; notice = nil
            clearCredit()
        }
        .onChange(of: state.accountPresentationUnavailable) { if state.accountPresentationUnavailable { clearCredit() } }
        .onChange(of: state.accountAddressUnavailable) { if state.accountAddressUnavailable { clearCredit() } }
        .task(id: state.personalPresentationScope) {
            perform {
                try await loadAll()
                if !embedded { try await openNativePlan() }
            }
        }
        .task(id: state.sessionAuthorizationContextID) {
            for await result in StoreKit.Transaction.updates {
                guard !Task.isCancelled else { return }
                guard case .verified(let transaction) = result else { continue }
                if transaction.productType == .consumable, let credit = presentedCredit,
                   credit.acceptsApplePurchase(productID: transaction.productID, accountToken: transaction.appAccountToken) {
                    if !creditNeedsRefresh {
                        if operation != nil { refreshCreditAfterOperation = true }
                        else { perform { await loadCredit() } }
                    }
                } else if let plan,
                          plan.acceptsPurchase(productID: transaction.productID, accountToken: transaction.appAccountToken) {
                    perform { _ = try await reconcile(transaction) }
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && offer == nil && !showsSubscriptions { perform { try await loadAll() } }
        }
        .onDisappear {
            operationID = UUID()
            operation?.cancel()
            operation = nil
            refreshCreditAfterOperation = false
        }
    }

    @ViewBuilder private var planContent: some View {
        if let selected = offer, selected.authorizationID == state.sessionAuthorizationContextID {
            nativeOffer(selected)
        } else if showsSubscriptions {
            // Apple's management sheet owns this task's entire visible screen.
            Color.clear
        } else {
            List { planRows }
                .accessibilityIdentifier("plan-result")
                .navigationTitle(localized("Plan"))
                .navigationBarTitleDisplayMode(.inline)
        }
    }

    @ViewBuilder private var summaryRows: some View {
        Button {
            perform {
                try await loadAll()
                try await openNativePlan()
            }
        } label: {
            HStack {
                LabeledContent {
                    if let plan = presentedPlan {
                        Text(localized(plan.displayName))
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            .accessibilityValue(localized("Current plan"))
                            .accessibilityIdentifier("plan-status")
                    } else if notice == nil { ProgressView() }
                } label: {
                    SettingsLabel(title: localized("Subscription"), symbol: "creditcard", color: .gray)
                        .foregroundStyle(Color.primary)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .allowsHitTesting(operation == nil)
        .accessibilityIdentifier("plan-details")
        if let credit = presentedCredit, credit.appleProductID != nil || credit.availableUSDMicros > 0 || creditNotice != nil {
            creditRow(credit)
            if let creditNotice { creditStatus(creditNotice) }
        }
        if let notice, !showsPlan {
            Text(notice).font(.footnote).foregroundStyle(.secondary)
                .accessibilityIdentifier("plan-notice")
        }
    }

    private func openNativePlan() async throws {
        offer = nil
        if plan?.store == .apple {
            let context = state.sessionAuthorizationContextID
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive && $0.windows.contains(where: \.isKeyWindow) })
            else { throw BasstokTransportError.invalidResponse }
            showsSubscriptions = true
            defer { showsSubscriptions = false }
            if let groupID = product?.subscription?.subscriptionGroupID {
                try await AppStore.showManageSubscriptions(in: scene, subscriptionGroupID: groupID)
            } else {
                try await AppStore.showManageSubscriptions(in: scene)
            }
            try check(context)
            if embedded { try await loadAll() }
            else { dismiss() }
        } else {
            if let plan, plan.canUseAppleStore, !plan.isPaid, !confirmingPurchase,
               let product, let token = plan.appAccountToken {
                offer = Offer(product: product, token: token, authorizationID: state.sessionAuthorizationContextID)
            }
            if embedded { showsPlan = true }
        }
    }

    private func nativeOffer(_ selected: Offer) -> some View {
        SubscriptionStoreView(subscriptions: [selected.product]) {
            VStack(alignment: .leading, spacing: 20) {
                Text(localized("Paid plan")).font(.title2)
                Text(localized("Monthly includes 20 billable minutes to supported mobile and landline numbers."))
                    .font(.body).foregroundStyle(.secondary)
                    .accessibilityIdentifier("plan-offer-benefit")
                Text(localized("Personal US numbers for calls and fax are in testing. Check My Number for setup and service availability."))
                    .font(.body).foregroundStyle(.secondary)
                    .accessibilityIdentifier("plan-offer-number")
                Text(localized("Subscribe opens Apple’s purchase confirmation. You can cancel there before buying."))
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("plan-offer-confirmation")
            }
            .padding(.horizontal, 24).padding(.vertical, 28)
        }
        .subscriptionStoreButtonLabel(.action)
        .storeButton(.hidden, for: .restorePurchases)
        .inAppPurchaseOptions { _ in [.appAccountToken(selected.token)] }
        .onInAppPurchaseCompletion { _, result in
            guard selected.authorizationID == state.sessionAuthorizationContextID else { return }
            perform(isPurchase: true) {
                switch try result.get() {
                case .success(.verified(let transaction)):
                    offer = nil
                    let verified = try await reconcile(transaction)
                    try check(selected.authorizationID)
                    if verified.isPaid, !verified.testPurchase, verified.tier == .monthly {
                        notice = localized("Your plan is active. Open My Number in Profile to check number setup.")
                    }
                    await loadCredit()
                case .success(.unverified(_, _)): throw BasstokTransportError.invalidResponse
                case .pending: offer = nil; notice = localized("Waiting for approval."); product = nil
                case .userCancelled: break
                @unknown default: throw BasstokTransportError.invalidResponse
                }
            }
        }
        .accessibilityIdentifier("plan-native-offer")
        .safeAreaInset(edge: .bottom) {
            restoreButton.font(.footnote).padding(12)
        }
        .disabled(operation != nil)
    }

    @ViewBuilder private var planRows: some View {
        if let plan = presentedPlan {
            Section {
                LabeledContent {
                    Text(localized("Current plan")).foregroundStyle(.secondary)
                } label: {
                    Text(localized(plan.displayName))
                        .accessibilityValue(localized("Current plan"))
                        .accessibilityIdentifier("plan-status")
                }
                if let until = plan.paidUntilMs, plan.isPaid {
                    LabeledContent(localized("Paid until")) {
                        Text(Date(timeIntervalSince1970: Double(until) / 1_000), style: .date)
                    }
                }
                if plan.testPurchase {
                    Text(localized("Test purchase")).foregroundStyle(.secondary)
                        .accessibilityIdentifier("plan-test-purchase")
                }
            }
            if plan.store == .googlePlay {
                Section {
                    Text(localized("This subscription is managed through Google Play."))
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("plan-google-play")
                    if plan.acknowledgementPending {
                        Text(localized("Google Play is still confirming this purchase. Refresh to check its status."))
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("plan-pending")
                    }
                }
            } else if !plan.isPaid && product == nil && operation == nil && notice == nil {
                Section {
                    LabeledContent(localized("Paid plan"), value: localized("Not available yet"))
                        .accessibilityIdentifier("plan-unavailable")
                }
            }
        }
        if presentedPlan == nil && notice == nil {
            Section { ProgressView().accessibilityLabel(localized("Loading…")) }
        }
        if let notice {
            Section {
                Text(notice).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("plan-notice")
                Button(localized("Refresh")) {
                    perform { try await loadAll(); try await openNativePlan() }
                }
                .accessibilityIdentifier("plan-refresh")
                .disabled(operation != nil)
            }
        }
        if !embedded, let credit = presentedCredit, credit.appleProductID != nil || credit.availableUSDMicros > 0 || creditNotice != nil {
            Section {
                creditRow(credit)
                if let creditNotice { creditStatus(creditNotice) }
            }
        }
        if presentedPlan?.canUseAppleStore == true { Section { restoreButton } }
    }

    @ViewBuilder private func creditRow(_ credit: CallingCredit) -> some View {
        LabeledContent(localized("Calling credit"), value: callingDollars(credit.availableUSDMicros))
            .accessibilityIdentifier("calling-credit-balance")
        if let creditProduct, !confirmingCredit, creditProduct.id == credit.appleProductID {
            Button(localized("Add {0} · {1}", callingDollars(credit.creditUSDMicros), creditProduct.displayPrice)) {
                perform { await purchaseCredit(creditProduct, expected: credit) }
            }
            .disabled(operation != nil)
            .accessibilityIdentifier("calling-credit-buy")
        }
    }

    @ViewBuilder private func creditStatus(_ message: String) -> some View {
        Text(message).font(.footnote).foregroundStyle(.secondary)
            .accessibilityIdentifier("calling-credit-notice")
        if creditProduct == nil && operation == nil {
            Button(localized("Refresh")) { perform { await loadCredit() } }
                .accessibilityIdentifier("calling-credit-refresh")
        }
    }

    private var restoreButton: some View {
        Button(localized("Restore purchases")) {
            let context = state.sessionAuthorizationContextID
            perform {
                offer = nil
                try check(context)
                try await AppStore.sync()
                try check(context)
                try await loadAll()
                try await openNativePlan()
            }
        }
        .accessibilityIdentifier("plan-restore")
        .disabled(operation != nil)
    }

    private func perform(isPurchase: Bool = false, _ action: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        let identity = UUID()
        let context = state.sessionAuthorizationContextID
        operationID = identity
        notice = nil
        operation = Task {
            defer {
                if operationID == identity {
                    operation = nil
                    if refreshCreditAfterOperation, !Task.isCancelled, context == state.sessionAuthorizationContextID {
                        refreshCreditAfterOperation = false
                        if !creditNeedsRefresh { perform { await loadCredit() } }
                    }
                }
            }
            do {
                try check(context)
                try await action()
            } catch is CancellationError {
            } catch {
                guard operationID == identity, context == state.sessionAuthorizationContextID, !Task.isCancelled else { return }
                product = nil
                offer = nil
                if let denial = error as? BasstokAPIError, [401, 403, 404, 421].contains(denial.status) {
                    plan = nil; planScope = nil
                }
                if confirmingPurchase { notice = localized("Your purchase is awaiting confirmation. Try again.") }
                else { notice = localized(isPurchase ? "Couldn’t start this purchase. Try again." : "Couldn’t load the plan. Try again.") }
                if error is PurchaseFailure {
                    notice = localized("This Apple subscription belongs to another Account. Recover that Account to use it.")
                }
                if let error = error as? BasstokAPIError, error.code == "plan_denied" {
                    plan = nil; planScope = nil
                    offer = nil
                    notice = localized("Only the Account creator can manage this plan.")
                }
            }
        }
    }

    private func check(_ context: UUID) throws {
        guard !Task.isCancelled, context == state.sessionAuthorizationContextID else { throw CancellationError() }
    }

    private func loadAll() async throws {
        do {
            try await load()
        } catch {
            if !(error is CancellationError) { await loadCredit() }
            throw error
        }
        await loadCredit()
    }

    private func clearCredit() {
        credit = nil; creditScope = nil; creditProduct = nil; creditNotice = nil
        creditNeedsRefresh = false; confirmingCredit = false; refreshCreditAfterOperation = false
    }

    private func readCredit(context: UUID, scope: PersonalPresentation.Scope) async throws -> CallingCredit {
        let current = try await state.callingCredit()
        try checkCredit(context, scope: scope)
        let binding = presentedCredit?.appAccountToken ?? presentedPlan?.appAccountToken
        guard binding == nil || current.appAccountToken == binding else { throw BasstokTransportError.invalidResponse }
        credit = current; creditScope = scope
        return current
    }

    private func checkCredit(_ context: UUID, scope: PersonalPresentation.Scope) throws {
        try check(context)
        guard scope == state.personalPresentationScope, state.isAuthenticated,
              !state.accountPresentationUnavailable, !state.accountAddressUnavailable else { throw CancellationError() }
    }

    private func loadCredit() async {
        guard BasstokDistribution.includesPaidOffer, state.isAuthenticated else { clearCredit(); return }
        let context = state.sessionAuthorizationContextID
        let scope = state.personalPresentationScope
        creditProduct = nil
        if creditNeedsRefresh { creditNotice = nil; creditNeedsRefresh = false }
        do {
            let current = try await readCredit(context: context, scope: scope)
            guard let productID = current.appleReconciliationProductID else { return }
            guard try await !reconcileCredit(current, storeProductID: productID, context: context, scope: scope),
                  presentedCredit?.appleProductID == productID else { return }
            let product = try await Product.products(for: [productID]).first
            try checkCredit(context, scope: scope)
            guard let product, product.id == productID, product.type == .consumable, product.price > 0 else {
                if creditNotice == nil { creditNotice = localized("Calling credit isn’t available in this store.") }
                return
            }
            creditProduct = product
        } catch {
            creditFailure(error, context: context, scope: scope)
        }
    }

    private func creditFailure(_ error: Error, context: UUID, scope: PersonalPresentation.Scope) {
        guard !(error is CancellationError), (try? checkCredit(context, scope: scope)) != nil else { return }
        if let denial = error as? BasstokAPIError, [401, 403, 404, 421].contains(denial.status) { clearCredit() }
        else {
            creditProduct = nil
            creditNeedsRefresh = true
            creditNotice = localized("Calling credit could not be checked. Try again.")
        }
    }

    private func reconcileCredit(_ current: CallingCredit, storeProductID: String, context: UUID,
                                 scope: PersonalPresentation.Scope) async throws -> Bool {
        var count = 0
        var pending = false
        for await result in StoreKit.Transaction.unfinished {
            try checkCredit(context, scope: scope)
            count += 1
            guard count <= 64 else { throw BasstokTransportError.invalidResponse }
            switch result {
            case let .verified(transaction) where transaction.productID == storeProductID:
                guard current.acceptsApplePurchase(productID: transaction.productID, accountToken: transaction.appAccountToken) else {
                    creditNotice = localized("This calling credit purchase belongs to another Account.")
                    return true
                }
                if try await !verifyCredit(transaction, current: current, context: context, scope: scope) { pending = true }
            case let .unverified(transaction, _) where transaction.productID == storeProductID:
                throw BasstokTransportError.invalidResponse
            default: break
            }
        }
        if pending { creditNotice = localized("Calling credit is awaiting confirmation.") }
        return pending
    }

    private func purchaseCredit(_ offered: Product, expected: CallingCredit) async {
        let context = state.sessionAuthorizationContextID
        let scope = state.personalPresentationScope
        creditProduct = nil
        creditNotice = nil
        do {
            let current = try await readCredit(context: context, scope: scope)
            guard current.appleProductID == offered.id, current.creditUSDMicros == expected.creditUSDMicros,
                  let token = current.appAccountToken, token == expected.appAccountToken else { throw BasstokTransportError.invalidResponse }
            guard try await !reconcileCredit(current, storeProductID: offered.id, context: context, scope: scope),
                  presentedCredit?.appleProductID == offered.id else { return }
            let products = try await Product.products(for: [offered.id])
            try checkCredit(context, scope: scope)
            guard let fresh = products.first, fresh.id == offered.id, fresh.type == .consumable, fresh.price > 0
            else { throw BasstokTransportError.invalidResponse }
            guard fresh.displayPrice == offered.displayPrice, fresh.price == offered.price else {
                creditProduct = fresh; return
            }
            switch try await fresh.purchase(options: [.appAccountToken(token)]) {
            case let .success(.verified(transaction)):
                try checkCredit(context, scope: scope)
                if try await verifyCredit(transaction, current: current, context: context, scope: scope) {
                    await loadCredit()
                } else {
                    confirmingCredit = true
                }
            case .success(.unverified(_, _)): throw BasstokTransportError.invalidResponse
            case .pending:
                try checkCredit(context, scope: scope)
                confirmingCredit = true
                creditNotice = localized("Waiting for approval.")
            case .userCancelled:
                try checkCredit(context, scope: scope)
                creditProduct = fresh
            @unknown default: throw BasstokTransportError.invalidResponse
            }
        } catch {
            creditFailure(error, context: context, scope: scope)
        }
    }

    private func verifyCredit(_ transaction: StoreKit.Transaction, current: CallingCredit, context: UUID,
                              scope: PersonalPresentation.Scope) async throws -> Bool {
        try checkCredit(context, scope: scope)
        guard transaction.productType == .consumable, transaction.purchasedQuantity == 1,
              current.acceptsApplePurchase(productID: transaction.productID, accountToken: transaction.appAccountToken)
        else { throw BasstokTransportError.invalidResponse }
        let verified = try await state.callingCredit(transactionID: String(transaction.id))
        try checkCredit(context, scope: scope)
        guard verified.appAccountToken == current.appAccountToken,
              verified.appleReconciliationProductID == current.appleReconciliationProductID,
              let status = verified.purchaseStatus else { throw BasstokTransportError.invalidResponse }
        credit = verified
        switch status {
        case .pending:
            creditNotice = localized("Calling credit is awaiting confirmation.")
            return false
        case .credited: creditNotice = localized("Calling credit added.")
        case .refunded: creditNotice = localized("This calling credit purchase was refunded.")
        case .test: creditNotice = localized("This test purchase added no calling credit.")
        }
        await transaction.finish()
        try checkCredit(context, scope: scope)
        confirmingCredit = false
        return true
    }

    private func load() async throws {
        let context = state.sessionAuthorizationContextID
        let scope = state.personalPresentationScope
        var current = try await state.accountPlan()
        try check(context)
        plan = current; planScope = scope
        product = nil
        if let store = current.store {
            let refreshed = try await state.accountPlan(refresh: store)
            try check(context)
            guard refreshed.store == store, refreshed.appAccountToken == current.appAccountToken else {
                throw BasstokTransportError.invalidResponse
            }
            current = refreshed
        }
        plan = current
        guard current.canUseAppleStore, let productID = current.productID else { return }
        // A freshly confirmed paid plan can open Apple's management directly.
        // Recover an unconfirmed purchase only when the server is not yet paid;
        // subsequent transaction changes still use the existing updates task.
        if !current.isPaid {
            var count = 0
            for await result in StoreKit.Transaction.currentEntitlements {
                try check(context)
                count += 1
                guard count <= 64 else { throw BasstokTransportError.invalidResponse }
                guard case .verified(let transaction) = result else { throw BasstokTransportError.invalidResponse }
                if transaction.productID == productID || transaction.productID == current.enterpriseProductID {
                    guard current.acceptsPurchase(productID: transaction.productID, accountToken: transaction.appAccountToken)
                    else { throw PurchaseFailure.anotherAccount }
                    _ = try await reconcile(transaction)
                }
            }
        }
        let products = try await Product.products(for: [productID])
        try check(context)
        guard let selected = products.first, selected.id == productID,
              selected.type == .autoRenewable, selected.subscription?.subscriptionPeriod.unit == .month,
              selected.subscription?.subscriptionPeriod.value == 1 else { return }
        product = selected
    }

    private func reconcile(_ transaction: StoreKit.Transaction) async throws -> AccountPlan {
        let context = state.sessionAuthorizationContextID
        guard let current = plan,
              transaction.productType == .autoRenewable,
              current.acceptsPurchase(productID: transaction.productID, accountToken: transaction.appAccountToken)
        else { throw PurchaseFailure.anotherAccount }
        confirmingPurchase = true
        let verified = try await state.accountPlan(refresh: .apple, originalTransactionID: String(transaction.originalID))
        try check(context)
        guard verified.store == .apple, verified.appAccountToken == current.appAccountToken else {
            throw BasstokTransportError.invalidResponse
        }
        plan = verified
        await transaction.finish()
        confirmingPurchase = false
        return verified
    }
}

func callingDollars(_ micros: UInt64) -> String {
    let value = Decimal(micros) / 1_000_000
    return value.formatted(.currency(code: "USD").presentation(.isoCode)
        .precision(.fractionLength(2...6)).locale(AppLocalization.locale))
}
