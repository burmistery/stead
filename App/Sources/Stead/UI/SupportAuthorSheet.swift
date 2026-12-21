import SwiftUI
import SteadCore

/// Лист «Поддержать автора» (макет `s-support`): три фиксированных
/// consumable-варианта App Store, цена приходит из StoreKit в валюте региона.
struct SupportAuthorSheet: View {
    @StateObject private var support = SupportAuthorStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: String?

    private var selectedProductID: String? {
        if let selectedID, support.products.contains(where: { $0.id == selectedID }) {
            return selectedID
        }
        return support.products.first?.id
    }

    private var isPurchasing: Bool {
        if case .purchasing = support.purchaseState { return true }
        return false
    }

    private var isPending: Bool {
        if case .pending = support.purchaseState { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                content
                    .padding(.horizontal, SteadMetrics.screenPadding)
                    .padding(.top, 6)
                    .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .steadScreenBackground()
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(isPurchasing)
        .onAppear {
            if !isPending && !isPurchasing {
                Task { await support.loadProducts() }
            }
        }
        .onDisappear {
            support.resetPurchaseState()
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button {
                support.resetPurchaseState()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SteadColors.label2)
                    .frame(width: 30, height: 30)
                    .background(SteadColors.bg2, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(isPurchasing)
            .opacity(isPurchasing ? 0.4 : 1)
            .accessibilityLabel("Закрыть")

            Spacer(minLength: 0)
            Text(loc("Поддержать автора"))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(SteadColors.label)
            Spacer(minLength: 0)

            Color.clear.frame(width: 30, height: 30)
        }
        .padding(.horizontal, SteadMetrics.screenPadding)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private var content: some View {
        if isPending {
            pendingState
        } else if case .success = support.purchaseState {
            successState
        } else if case .failed(let message) = support.purchaseState, case .loaded = support.loadState {
            errorState(message: message, retry: retryPurchase)
        } else {
            switch support.loadState {
            case .idle, .loading:
                loadingState
            case .empty:
                errorState(message: loc(SupportAuthorLogic.emptyLoadMessage), retry: retryLoad)
            case .failed(let message):
                errorState(message: loc(message), retry: retryLoad)
            case .loaded:
                selectState
            }
        }
    }

    private var loadingState: some View {
        VStack(spacing: 12) {
            ProgressView()
                .tint(SteadColors.blue)
            Text(loc("Загружаю варианты…"))
                .font(SteadFont.caption)
                .foregroundStyle(SteadColors.label2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
    }

    private var selectState: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(loc("Спасибо, что поддерживаете Stead."))
                .font(SteadFont.caption)
                .foregroundStyle(SteadColors.label2)
                .padding(.horizontal, 4)
                .padding(.bottom, 10)

            VStack(spacing: 10) {
                ForEach(support.products) { product in
                    amountRow(product)
                }
            }

            Text(loc("Цена указана в валюте вашего региона."))
                .font(SteadFont.caption)
                .foregroundStyle(SteadColors.label2)
                .padding(.horizontal, 4)
                .padding(.top, 8)

            Button {
                guard let productID = selectedProductID else { return }
                Task { await support.purchase(productID: productID) }
            } label: {
                HStack(spacing: 8) {
                    if isPurchasing {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    }
                    Text(loc("Поддержать"))
                        .font(.system(size: 16, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(SteadColors.blue, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .opacity(isPurchasing || selectedProductID == nil ? 0.55 : 1)
            }
            .buttonStyle(.plain)
            .disabled(isPurchasing || selectedProductID == nil || !support.canPurchase)
            .padding(.top, 16)
        }
    }

    private func amountRow(_ product: SupportProduct) -> some View {
        let isOn = selectedProductID == product.id
        return Button {
            guard !isPurchasing else { return }
            selectedID = product.id
        } label: {
            HStack(spacing: 12) {
                Circle()
                    .strokeBorder(isOn ? SteadColors.blue : SteadColors.label3, lineWidth: 1.5)
                    .background(
                        Circle()
                            .fill(isOn ? SteadColors.blue : Color.clear)
                            .padding(6)
                    )
                    .frame(width: 22, height: 22)
                Text(product.displayPrice)
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                Spacer(minLength: 8)
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(isOn ? SteadColors.blue.opacity(0.08) : SteadColors.bg2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(isOn ? SteadColors.blue : Color.white.opacity(0.06), lineWidth: isOn ? 1.5 : 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isPurchasing)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private var pendingState: some View {
        VStack(spacing: 12) {
            ProgressView()
                .tint(SteadColors.blue)
            Text(loc("Ожидает подтверждения"))
                .font(SteadFont.caption)
                .foregroundStyle(SteadColors.label2)
            Button {
                dismiss()
            } label: {
                Text(loc("Закрыть"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SteadColors.blue)
                    .padding(.top, 6)
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    private var successState: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(GlyphTint.pink.gradient)
                Image(systemName: "heart.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 56, height: 56)
            .padding(.bottom, 4)

            Text(loc("Спасибо за поддержку!"))
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(SteadColors.label)

            Button {
                support.resetPurchaseState()
                dismiss()
            } label: {
                Text(loc("Готово"))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(SteadColors.blue, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
    }

    private func errorState(message: String, retry: @escaping () -> Void) -> some View {
        VStack(spacing: 14) {
            Text(message)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(SteadColors.label)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: retry) {
                Text(loc("Повторить"))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(SteadColors.blue, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    private func retryLoad() {
        Task { await support.retryLoad() }
    }

    private func retryPurchase() {
        guard let productID = selectedProductID else {
            retryLoad()
            return
        }
        support.resetPurchaseState()
        Task { await support.purchase(productID: productID) }
    }
}
