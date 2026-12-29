import SwiftUI

/// Launch mode for `ICloudAccountEditor`.
struct ICloudEditorRequest: Identifiable {
  enum Mode {
    case add
    case reauth(ICloudAccountConfig)
    case pcsApproval(ICloudAccountConfig, [ICloudPcsService])
  }

  let id = UUID()
  let mode: Mode

  static func add() -> ICloudEditorRequest { ICloudEditorRequest(mode: .add) }
  static func reauth(_ account: ICloudAccountConfig) -> ICloudEditorRequest {
    ICloudEditorRequest(mode: .reauth(account))
  }
  static func pcsApproval(_ account: ICloudAccountConfig, services: [ICloudPcsService])
    -> ICloudEditorRequest
  {
    ICloudEditorRequest(mode: .pcsApproval(account, services))
  }
}

/// Concept C Luminous Glass multi-step sign-in, 2FA (Push + SMS), `.cn` auto-switch,
/// re-authentication, and ADP PCS approval sheet for unified iCloud Server.
///
/// Security invariant: password and 6-digit verification code live strictly in local `@State`
/// (never `@SceneStorage`, never persisted, never in `AppModel`) and are cleared on finish/cancel.
struct ICloudAccountEditor: View {
  @ObservedObject private var l10n = L10nStore.shared
  @EnvironmentObject var model: AppModel
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var scheme

  let request: ICloudEditorRequest
  var onCompleted: (() -> Void)? = nil

  private enum Step {
    case credentials
    case signingIn
    case twoFactor(ICloudTwoFactorChallenge)
    case pcsApproval(account: ICloudAccountConfig, services: [ICloudPcsService])
  }

  @State private var step: Step = .credentials
  @State private var accountLabel = ""
  @State private var appleId = ""
  @State private var password = ""
  @State private var region: ICloudRegion = .auto
  @State private var verificationCode = ""
  @State private var working = false
  @State private var errorMessage: String?
  @State private var pcsStatusMessage: String?
  @State private var activeSession: ICloudSessionClient?
  @State private var activeTask: Task<Void, Never>?
  @State private var didBootstrap = false

  private var existingAccount: ICloudAccountConfig? {
    switch request.mode {
    case .add: return nil
    case .reauth(let acc): return acc
    case .pcsApproval(let acc, _): return acc
    }
  }

  private var isReauth: Bool {
    if case .reauth = request.mode { return true }
    return false
  }

  private var isExplicitPcsMode: Bool {
    if case .pcsApproval = request.mode { return true }
    return false
  }

  private var navTitle: String {
    switch request.mode {
    case .add: return L10n.tr(.icloudSignInTitle)
    case .reauth: return L10n.tr(.icloudReauthTitle)
    case .pcsApproval: return L10n.tr(.icloudAdpTitle)
    }
  }

  var body: some View {
    let _ = l10n.resolved
    NavigationStack {
      ZStack {
        LuminousCanvasBackground()
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            if let err = errorMessage {
              errorCard(err)
            }

            switch step {
            case .credentials:
              credentialsSection
            case .signingIn:
              signingInSection
            case .twoFactor(let challenge):
              twoFactorSection(challenge)
            case .pcsApproval(let account, let services):
              pcsApprovalSection(account: account, services: services)
            }
          }
          .padding(16)
        }
      }
      .navigationTitle(navTitle)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.tr(.cancel)) {
            cancelAndDismiss()
          }
        }
      }
      .onAppear {
        bootstrapIfNeeded()
      }
      .onDisappear {
        activeTask?.cancel()
        activeSession?.cancelSignIn()
        password = ""
        verificationCode = ""
      }
    }
  }

  // MARK: - Subviews

  private func errorCard(_ message: String) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(LuminousPalette.crimson(scheme))
      Text(message)
        .font(.footnote.weight(.medium))
        .foregroundStyle(LuminousPalette.ink(scheme))
      Spacer(minLength: 0)
    }
    .padding(13)
    .luminousGlassCard(cornerRadius: 16, emphasis: .strong, shadowRadius: 6)
  }

  private var credentialsSection: some View {
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 12) {
          ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .fill(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.24 : 0.14))
            Image(systemName: "icloud.fill")
              .font(.system(size: 20, weight: .semibold))
              .foregroundStyle(LuminousPalette.brandAccentText(scheme))
          }
          .frame(width: 44, height: 44)

          VStack(alignment: .leading, spacing: 2) {
            Text(L10n.tr(.serverICloudTitle))
              .font(.headline.weight(.bold))
              .foregroundStyle(LuminousPalette.ink(scheme))
            Text(L10n.tr(.modalAddServerICloudSub))
              .font(.caption)
              .foregroundStyle(LuminousPalette.ink3(scheme))
          }
        }

        TextField(L10n.tr(.icloudAccountNamePlaceholder), text: $accountLabel)
          .luminousTextField()

        TextField(L10n.tr(.icloudAppleId), text: $appleId)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .keyboardType(.emailAddress)
          .disabled(isReauth)
          .opacity(isReauth ? 0.72 : 1)
          .luminousTextField()

        SecureField(L10n.tr(.icloudPassword), text: $password)
          .luminousTextField()

        HStack(spacing: 6) {
          Image(systemName: "lock.shield.fill")
            .font(.caption)
            .foregroundStyle(LuminousPalette.emerald)
          Text(L10n.tr(.icloudPasswordNotSaved))
            .font(.caption2)
            .foregroundStyle(LuminousPalette.ink3(scheme))
        }
        .padding(.horizontal, 2)
      }
      .padding(14)
      .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)

      VStack(alignment: .leading, spacing: 8) {
        LuminousSectionHeader(L10n.tr(.icloudRegion))
        LuminousSegmentedCapsule(
          options: ICloudRegion.allCases,
          selection: $region
        ) { option in
          switch option {
          case .auto: return L10n.tr(.icloudRegionAuto)
          case .global: return L10n.tr(.icloudRegionGlobal)
          case .china: return L10n.tr(.icloudRegionChina)
          }
        }
      }

      Button {
        beginSignIn()
      } label: {
        Text(L10n.tr(.icloudContinue))
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(LuminousPrimaryButtonStyle())
      .disabled(
        working
          || appleId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          || password.isEmpty
      )
      .opacity(
        working
          || appleId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          || password.isEmpty
          ? 0.45 : 1
      )
    }
  }

  private var signingInSection: some View {
    VStack(spacing: 14) {
      ProgressView()
        .tint(LuminousPalette.brandBlue)
        .scaleEffect(1.1)
      Text(L10n.tr(.icloudSigningIn))
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(LuminousPalette.ink(scheme))
    }
    .frame(maxWidth: .infinity)
    .padding(28)
    .luminousGlassCard(cornerRadius: 22, emphasis: .standard, shadowRadius: 8)
  }

  @ViewBuilder
  private func twoFactorSection(_ challenge: ICloudTwoFactorChallenge) -> some View {
    VStack(alignment: .leading, spacing: 14) {
      if challenge.regionSwitchedToChina {
        HStack(alignment: .top, spacing: 8) {
          Image(systemName: "globe.asia.australia.fill")
            .foregroundStyle(LuminousPalette.brandAccentText(scheme))
          Text(L10n.tr(.icloud2faChinaSwitchHint))
            .font(.caption.weight(.medium))
            .foregroundStyle(LuminousPalette.ink2(scheme))
        }
        .padding(12)
        .luminousGlassCard(cornerRadius: 16, emphasis: .subtle, shadowRadius: 4)
      }

      VStack(alignment: .leading, spacing: 12) {
        Text(L10n.tr(.icloud2faTitle))
          .font(.headline.weight(.bold))
          .foregroundStyle(LuminousPalette.ink(scheme))

        switch challenge.mode {
        case .push:
          Text(L10n.tr(.icloud2faPushHint))
            .font(.subheadline)
            .foregroundStyle(LuminousPalette.ink2(scheme))

          codeEntryField

          Button {
            submitTwoFactorCode(challenge: challenge)
          } label: {
            HStack(spacing: 8) {
              if working { ProgressView().tint(.white).controlSize(.small) }
              Text(working ? L10n.tr(.verifyingEllipsis) : L10n.tr(.icloudVerify))
            }
            .frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousPrimaryButtonStyle())
          .disabled(working || verificationCode.trimmingCharacters(in: .whitespaces).count < 6)

          HStack(spacing: 10) {
            Button {
              resendPush()
            } label: {
              Text(L10n.tr(.icloudResendPush))
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
            .disabled(working)

            Button {
              switchToSMS(challenge: challenge)
            } label: {
              Text(L10n.tr(.icloudUseSms))
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
            .disabled(working)
          }

        case .smsPickPhone:
          Text(L10n.tr(.icloudSelectPhone))
            .font(.subheadline)
            .foregroundStyle(LuminousPalette.ink2(scheme))

          VStack(spacing: 8) {
            ForEach(challenge.phones) { phone in
              Button {
                sendSMSTo(phone: phone, challenge: challenge)
              } label: {
                HStack {
                  Image(systemName: "message.fill")
                    .foregroundStyle(LuminousPalette.brandAccentText(scheme))
                  Text(phone.displayNumber)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(LuminousPalette.ink(scheme))
                  Spacer()
                  Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(LuminousPalette.ink4(scheme))
                }
                .padding(12)
                .background(
                  LuminousPalette.pillMuted(scheme),
                  in: RoundedRectangle(cornerRadius: 13, style: .continuous))
              }
              .buttonStyle(.plain)
              .disabled(working)
            }
          }

        case .smsCode(let phone):
          Text(L10n.fmt(.icloud2faSmsHintFmt, phone.displayNumber))
            .font(.subheadline)
            .foregroundStyle(LuminousPalette.ink2(scheme))

          codeEntryField

          Button {
            submitTwoFactorCode(challenge: challenge)
          } label: {
            HStack(spacing: 8) {
              if working { ProgressView().tint(.white).controlSize(.small) }
              Text(working ? L10n.tr(.verifyingEllipsis) : L10n.tr(.icloudVerify))
            }
            .frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousPrimaryButtonStyle())
          .disabled(working || verificationCode.trimmingCharacters(in: .whitespaces).count < 6)

          Button {
            sendSMSTo(phone: phone, challenge: challenge)
          } label: {
            Text(L10n.tr(.icloudUseSms))
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
          .disabled(working)
        }
      }
      .padding(16)
      .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)
    }
  }

  private var codeEntryField: some View {
    TextField(L10n.tr(.icloud2faCode), text: $verificationCode)
      .keyboardType(.numberPad)
      .textContentType(.oneTimeCode)
      .font(.title3.weight(.bold).monospacedDigit())
      .multilineTextAlignment(.center)
      .luminousTextField()
      .onChange(of: verificationCode) { _, newValue in
        let digits = String(newValue.filter(\.isNumber).prefix(6))
        if digits != newValue { verificationCode = digits }
      }
  }

  private func pcsApprovalSection(account: ICloudAccountConfig, services: [ICloudPcsService])
    -> some View
  {
    VStack(spacing: 16) {
      ZStack {
        Circle()
          .fill(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.24 : 0.14))
        Image(systemName: "checkmark.shield.fill")
          .font(.system(size: 28, weight: .semibold))
          .foregroundStyle(LuminousPalette.brandAccentText(scheme))
      }
      .frame(width: 64, height: 64)

      Text(L10n.tr(.icloudAdpTitle))
        .font(.headline.weight(.bold))
        .foregroundStyle(LuminousPalette.ink(scheme))
        .multilineTextAlignment(.center)

      Text(pcsStatusMessage ?? L10n.tr(.icloudAdpDesc))
        .font(.subheadline)
        .foregroundStyle(LuminousPalette.ink2(scheme))
        .multilineTextAlignment(.center)

      if working {
        ProgressView()
          .tint(LuminousPalette.brandBlue)
      } else {
        Button {
          startPcsPolling(account: account, services: services)
        } label: {
          Text(L10n.tr(.retry))
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(LuminousPrimaryButtonStyle())
      }
    }
    .frame(maxWidth: .infinity)
    .padding(22)
    .luminousGlassCard(cornerRadius: 22, emphasis: .standard, shadowRadius: 10)
  }

  // MARK: - Actions

  private func bootstrapIfNeeded() {
    guard !didBootstrap else { return }
    didBootstrap = true
    switch request.mode {
    case .add:
      accountLabel = "iCloud"
      appleId = ""
      region = .auto
      step = .credentials
    case .reauth(let acc):
      accountLabel = acc.name
      appleId = acc.appleId
      region = acc.region
      step = .credentials
    case .pcsApproval(let acc, let services):
      accountLabel = acc.name
      appleId = acc.appleId
      region = acc.region
      step = .pcsApproval(account: acc, services: services)
      let session = ICloudSessionClient(
        account: acc,
        secretStore: model.icloudSecretStore
      )
      activeSession = session
      startPcsPolling(account: acc, services: services)
    }
  }

  private func cancelAndDismiss() {
    activeTask?.cancel()
    activeSession?.cancelSignIn()
    password = ""
    verificationCode = ""
    dismiss()
  }

  private func beginSignIn() {
    errorMessage = nil
    working = true
    step = .signingIn
    let cleanId = appleId.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanLabel = accountLabel.trimmingCharacters(in: .whitespacesAndNewlines)
    let pwd = password
    let baseAccount =
      existingAccount
      ?? ICloudAccountConfig(
        name: cleanLabel.isEmpty ? "iCloud" : cleanLabel,
        appleId: cleanId,
        region: region
      )
    let session = ICloudSessionClient(
      account: baseAccount,
      secretStore: model.icloudSecretStore
    )
    activeSession = session

    activeTask?.cancel()
    activeTask = Task {
      do {
        let result = try await session.startSignIn(
          appleId: cleanId,
          password: pwd,
          region: region,
          accountLabel: cleanLabel.isEmpty ? nil : cleanLabel
        )
        await MainActor.run {
          working = false
          handleStepResult(result)
        }
      } catch is CancellationError {
        await MainActor.run {
          working = false
          step = .credentials
        }
      } catch {
        await MainActor.run {
          working = false
          password = ""
          errorMessage = error.localizedDescription
          step = .credentials
        }
      }
    }
  }

  private func submitTwoFactorCode(challenge: ICloudTwoFactorChallenge) {
    guard let session = activeSession else { return }
    let code = verificationCode.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !code.isEmpty else { return }
    errorMessage = nil
    working = true

    activeTask?.cancel()
    activeTask = Task {
      do {
        let result: ICloudSignInStepResult
        switch challenge.mode {
        case .push, .smsPickPhone:
          result = try await session.verifyPush2FACode(code)
        case .smsCode(let phone):
          result = try await session.verifySMS2FACode(code, phone: phone)
        }
        await MainActor.run {
          working = false
          verificationCode = ""
          handleStepResult(result)
        }
      } catch is CancellationError {
        await MainActor.run { working = false }
      } catch {
        await MainActor.run {
          working = false
          verificationCode = ""
          errorMessage = error.localizedDescription
        }
      }
    }
  }

  private func resendPush() {
    guard let session = activeSession else { return }
    errorMessage = nil
    working = true
    activeTask?.cancel()
    activeTask = Task {
      do {
        try await session.requestPushNotification()
        await MainActor.run { working = false }
      } catch {
        await MainActor.run {
          working = false
          errorMessage = error.localizedDescription
        }
      }
    }
  }

  private func switchToSMS(challenge: ICloudTwoFactorChallenge) {
    guard let session = activeSession else { return }
    errorMessage = nil
    working = true
    activeTask?.cancel()
    activeTask = Task {
      do {
        var phones = challenge.phones
        if phones.isEmpty {
          let state = try await session.fetchAuthState()
          phones = state.phones
        }
        if phones.count == 1, let only = phones.first {
          try await session.requestSMSCode(phone: only)
          await MainActor.run {
            working = false
            verificationCode = ""
            step = .twoFactor(
              ICloudTwoFactorChallenge(
                mode: .smsCode(phone: only),
                phones: phones,
                regionSwitchedToChina: challenge.regionSwitchedToChina
              ))
          }
        } else if !phones.isEmpty {
          await MainActor.run {
            working = false
            verificationCode = ""
            step = .twoFactor(
              ICloudTwoFactorChallenge(
                mode: .smsPickPhone,
                phones: phones,
                regionSwitchedToChina: challenge.regionSwitchedToChina
              ))
          }
        } else {
          await MainActor.run {
            working = false
            errorMessage = L10n.tr(.icloudFido2Unsupported)
          }
        }
      } catch {
        await MainActor.run {
          working = false
          errorMessage = error.localizedDescription
        }
      }
    }
  }

  private func sendSMSTo(phone: ICloudTrustedPhoneNumber, challenge: ICloudTwoFactorChallenge) {
    guard let session = activeSession else { return }
    errorMessage = nil
    working = true
    activeTask?.cancel()
    activeTask = Task {
      do {
        try await session.requestSMSCode(phone: phone)
        await MainActor.run {
          working = false
          verificationCode = ""
          step = .twoFactor(
            ICloudTwoFactorChallenge(
              mode: .smsCode(phone: phone),
              phones: challenge.phones,
              regionSwitchedToChina: challenge.regionSwitchedToChina
            ))
        }
      } catch {
        await MainActor.run {
          working = false
          errorMessage = error.localizedDescription
        }
      }
    }
  }

  private func handleStepResult(_ result: ICloudSignInStepResult) {
    switch result {
    case .signedIn(let account):
      password = ""
      verificationCode = ""
      finishAndPersist(account)
    case .needs2FA(let challenge):
      verificationCode = ""
      step = .twoFactor(challenge)
    case .needsPcsApproval(let account, let services):
      password = ""
      verificationCode = ""
      model.storeICloudAccount(account, invalidate: true)
      step = .pcsApproval(account: account, services: services)
      startPcsPolling(account: account, services: services)
    }
  }

  private func startPcsPolling(account: ICloudAccountConfig, services: [ICloudPcsService]) {
    guard let session = activeSession else { return }
    errorMessage = nil
    pcsStatusMessage = L10n.tr(.icloudAdpDesc)
    working = true

    activeTask?.cancel()
    let forcePcs = isExplicitPcsMode
    activeTask = Task {
      do {
        for svc in services {
          try await session.acquirePCSCookies(for: svc, force: forcePcs) { statusMsg in
            Task { @MainActor in
              pcsStatusMessage = statusMsg
            }
          }
        }
        await MainActor.run {
          working = false
          finishAndPersist(session.currentAccount)
        }
      } catch is CancellationError {
        await MainActor.run { working = false }
      } catch {
        await MainActor.run {
          working = false
          errorMessage = error.localizedDescription
        }
      }
    }
  }

  private func finishAndPersist(_ account: ICloudAccountConfig) {
    model.storeICloudAccount(account, invalidate: true)
    let toastKey: L10nKey
    switch request.mode {
    case .add: toastKey = .toastAddedICloudFmt
    case .reauth: toastKey = .toastSignedInICloudFmt
    case .pcsApproval: toastKey = .icloudPcsApprovedFmt
    }
    model.show(L10n.fmt(toastKey, account.displayTitle))
    NotificationCenter.default.post(name: .miniFileDidChange, object: nil)
    onCompleted?()
    dismiss()
  }
}
