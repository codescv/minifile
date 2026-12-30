// Copyright 2026 Google LLC
//
// Reactive single-language UI localization for MiniFile iOS (System Default,
// Simplified Chinese, English, Japanese). Instant live switching with zero app
// restart, immune to Bazel `.lproj` stripping.

import Combine
import Foundation

/// Concrete resolved UI language.
public enum ResolvedLanguage: String, Codable, CaseIterable, Hashable, Sendable {
  case zh
  case en
  case ja

  /// BCP-47 language tag used for `<html lang="...">` and JS `Intl` formatting in WebUI.
  public var htmlLang: String {
    switch self {
    case .zh: return "zh-CN"
    case .en: return "en"
    case .ja: return "ja"
    }
  }

  /// Foundation `Locale` matching this resolved language.
  public var locale: Locale {
    Locale(identifier: htmlLang)
  }
}

/// User-selectable UI language preference persisted in `settings.json`.
public enum AppLanguage: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
  case system
  case zh
  case en
  case ja

  public var id: String { rawValue }

  /// Resolves `choice` against `preferredLanguages` (`zh*` -> `.zh`, `ja*` -> `.ja`, else `.en`).
  public static func resolve(
    _ choice: AppLanguage,
    preferredLanguages: [String] = Locale.preferredLanguages
  ) -> ResolvedLanguage {
    switch choice {
    case .zh: return .zh
    case .en: return .en
    case .ja: return .ja
    case .system:
      guard let first = preferredLanguages.first?.lowercased() else { return .en }
      if first.hasPrefix("zh") { return .zh }
      if first.hasPrefix("ja") { return .ja }
      return .en
    }
  }

  public var resolved: ResolvedLanguage {
    Self.resolve(self)
  }

  /// Display name shown in the Settings language picker. Explicit languages always use their native
  /// autonym; `.system` follows the active language.
  public func displayName(in lang: ResolvedLanguage? = nil) -> String {
    switch self {
    case .system: return L10n.tr(.langSystemDefault, lang: lang)
    case .zh: return "中文"
    case .en: return "English"
    case .ja: return "日本語"
    }
  }
}

/// Observable store notifying SwiftUI views on `@MainActor` whenever the UI language changes.
@MainActor
public final class L10nStore: ObservableObject {
  public static let shared = L10nStore()

  @Published public private(set) var language: AppLanguage
  @Published public private(set) var resolved: ResolvedLanguage

  private init() {
    let choice = L10n.currentChoice
    self.language = choice
    self.resolved = L10n.currentLanguage
  }

  fileprivate func sync(choice: AppLanguage, resolved: ResolvedLanguage) {
    if self.language != choice { self.language = choice }
    if self.resolved != resolved { self.resolved = resolved }
  }
}

/// All localized UI string keys across MiniFile iOS (native UI, Core, TransferUI, and WebUI).
public enum L10nKey: String, CaseIterable, Sendable {
  // MARK: Common
  case ok
  case cancel
  case close
  case done
  case save
  case delete
  case remove
  case rename
  case copy
  case cut
  case paste
  case create
  case add
  case connect
  case disconnect
  case retry
  case clear
  case export
  case share
  case open
  case send
  case sendEllipsis
  case accept
  case decline
  case select
  case all
  case none
  case more
  case info
  case reset
  case go
  case folder
  case file
  case unknown
  case on
  case off
  case toggle
  case live
  case running
  case workingEllipsis
  case loadingEllipsis
  case searchingEllipsis
  case calculatingEllipsis
  case preparingEllipsis
  case connectingEllipsis
  case scanningEllipsis
  case testingEllipsis
  case verifyingEllipsis
  case signingInEllipsis
  case cancelled
  case readOnly
  case readOnlyLower
  case root
  case onMyIphone
  case receivedLabel

  // MARK: Language Selector
  case settingsLanguageHeader
  case langSystemDefault
  case settingsLanguageHint

  // MARK: Main Tabs
  case tabBrowse
  case tabTransfer
  case tabSettings

  // MARK: Core FileOperations / IncomingShare / VfsError / PersonalHotspot
  case opMoving
  case opCopying
  case opDeleting
  case opCompressing
  case opExtracting
  case opImporting
  case opPreparing
  case opSaving
  case opExportingFmt
  case opMovedVerb
  case opCopiedVerb
  case opDeletedVerb
  case errCannotMoveIntoSelfFmt
  case errCannotCopyIntoSelfFmt
  case errFileNameEmpty
  case errInvalidFileName
  case errInvalidFolderName
  case errFileNameSlashes
  case errFileNameInvalidChars
  case errFileNameTooLongFmt
  case incomingSummaryItemOne
  case incomingSummaryItemsFmt
  case incomingSummaryFolderOne
  case incomingSummaryFoldersFmt
  case incomingQuickCurrentFmt
  case incomingSavedSingleFmt
  case incomingSavedSingleFailedFmt
  case incomingSavedMultiFmt
  case incomingSavedMultiFailedFmt
  case incomingSaveFailedFmt
  case incomingNothingSaved
  case vfsNotFoundFmt
  case vfsAlreadyExistsFmt
  case vfsNotADirectoryFmt
  case vfsIsADirectoryFmt
  case vfsNotEmptyFmt
  case vfsInvalidNameFmt
  case vfsAccessDeniedFmt
  case vfsPathTraversalFmt
  case vfsReadOnly
  case vfsUnsupportedFmt
  case hotspotPassEmpty
  case hotspotPassTooShort
  case hotspotPassTooLong
  case hotspotPassInvalidChars

  // MARK: AppModel
  case toastCouldntOpenFmt
  case toastUnavailableFmt
  case toastMountedFmt
  case toastCouldNotMountFmt
  case toastRemovedFromFavorites
  case toastAddedToFavorites
  case toastAnotherOpRunning
  case toastAlreadyExistsFmt
  case toastCreatedFmt
  case toastExtractedToFolderFmt
  case toastExtractedFmt
  case opSummaryBaseOneFmt
  case opSummaryBaseManyFmt
  case opSummarySkippedFmt
  case opSummaryFailedFmt

  // MARK: LuminousDesignSystem
  case storageUsedCaps
  case deleteBodyDrive
  case deleteBodyPermanent
  case deleteFolderTitle
  case deleteFileTitle
  case deleteItemsTitleFmt
  case deleteItemsConfirmFmt
  case deleteMoreFmt
  case deleteSelectedItemsFmt
  case deleteItemsCountSizeFmt
  case deleteItemsSelectedFmt

  // MARK: RootView / HomeView / FavoritesView
  case statusServerLive
  case statusBleReady
  case statusHidden
  case a11yTransferStatus
  case storageUsageSummaryFmt
  case storageTapToBrowse
  case legendUsed
  case legendLocal
  case legendReceived
  case quickNewFolder
  case quickImport
  case quickAddServer
  case quickUsbMount
  case sectionFavorites
  case favoritesManage
  case favoritesEmptyTitle
  case favoritesEmptySubtitle
  case favoritesRestoreDefaults
  case favoritesReceivedSubtitle
  case sectionServers
  case serversConnectedCountFmt
  case serverDriveSubtitle
  case serverCloudBadge
  case serverFtpTitle
  case serverFtpSubtitle
  case actionRemoveAccount
  case actionEditServer
  case actionDeleteServer
  case actionUnmount
  case sectionExternal
  case externalMountedSubtitle
  case externalAddFolderOrUsb
  case externalFooterHint
  case modalNewFolderTitle
  case modalNewFolderInFmt
  case modalFolderNamePlaceholder
  case modalNewFolderDefault
  case modalAddServerTitle
  case modalAddServerMessage
  case modalAddServerFtpSub
  case modalAddServerDriveSub
  case modalRenameFavoriteTitle
  case modalNamePlaceholder
  case modalRemoveFavoriteTitle
  case modalRemoveFavoriteMessage
  case modalUnmountTitle
  case modalUnmountMessage
  case modalUnmountSubtitle
  case toastUnmountedFmt
  case modalDeleteFtpTitle
  case modalDeleteFtpMessage
  case toastRemovedFmt
  case modalRemoveDriveTitle
  case modalRemoveDriveMessage
  case toastImportedToReceivedFmt
  case actionMoveUp
  case actionMoveDown
  case actionRemoveFromFavorites
  case actionAddToFavorites
  case favoritesEmptySheetTitle
  case favoritesEmptySheetSubtitle
  case clipboardItemsMoveFmt
  case clipboardItemsCopyFmt
  case clipboardPasteHere
  case clipboardPasteToReceived

  // MARK: BrowserView / PropertiesSheet / DestinationPicker
  case sortName
  case sortSize
  case sortDate
  case sortType
  case sortSummaryFmt
  case sortByTitle
  case sortAscending
  case sortFoldersFirst
  case sortShowHidden
  case searchInFolderPlaceholder
  case a11ySearchFolder
  case selectedCountFmt
  case actionInvert
  case actionCopyToEllipsis
  case actionMoveToEllipsis
  case actionShareEllipsis
  case toastCutItemsFmt
  case toastCopiedItemsFmt
  case toastCopiedNameFmt
  case toastCutNameFmt
  case toastRenamedToFmt
  case toastImportedFmt
  case browserResultsCountFmt
  case browserItemOne
  case browserItemsCountFmt
  case emptyLocationUnavailable
  case emptyLocationUnavailableMsg
  case emptyCouldntLoadFolder
  case emptyNoResults
  case emptyNoResultsMsg
  case emptyFolderTitle
  case emptyFolderMsg
  case actionNewFile
  case actionImportFiles
  case a11yListView
  case a11yGridView
  case dockMove
  case dockArchive
  case dockCopyTo
  case actionCompressZip
  case actionExtractHere
  case actionExportAs
  case actionSendToDeviceEllipsis
  case actionProperties
  case modalNewFileTitle
  case modalFileNamePlaceholder
  case modalOpenInTextEditor
  case modalCompressMessageFmt
  case modalArchiveNamePlaceholder
  case modalCreateZip
  case propertiesCopyPath
  case toastPathCopied
  case propertiesLocationCaps
  case propertiesSizeTypeCaps
  case propertiesModifiedCaps
  case propertiesKindCaps
  case propertiesRemoteIdCaps
  case propertiesChecksumsCaps
  case checksumVerified
  case checksumMismatch
  case checksumVerifyPlaceholder
  case checksumCalculateBtn
  case toastHashCopiedFmt
  case a11yCopyHashFmt
  case destLocations
  case destMoveTo
  case destCopyTo
  case destNoSubfolders
  case destMoveHere
  case destCopyHere

  // MARK: SaveToFilesSheet
  case saveToFilesTitle
  case savingToFmt
  case saveRetryBtn
  case saveItemHeader
  case saveItemsHeader
  case saveItemsReadyFmt
  case a11yRemoveItemFmt
  case saveDestinationHeader
  case saveBrowseLocationsHeader
  case saveBrowseLocalSub
  case saveExternalSub
  case saveRemoteHint
  case saveFtpServersHeader
  case toastCancelledWithCountFmt
  case saveErrorUnavailableFmt
  case saveErrorFailed
  case saveUseFolder
  case saveHere
  case saveCreateFolderInFmt
  case saveLocationUnavailableMsg
  case saveConnectingToFmt
  case saveLoadingFolders
  case saveCouldntLoadFolders
  case saveNoSubfoldersMsg

  // MARK: Viewers
  case viewerCantOpenFile
  case viewerOpeningFmt
  case a11yQuickLook
  case viewerUnsavedTitle
  case viewerDiscardMessageFmt
  case viewerDiscardBtn
  case viewerKeepEditingBtn
  case pdfInvalid
  case pdfSearchPlaceholder
  case pdfModeScroll
  case pdfModePages
  case pdfGoToPageTitle
  case pdfGoToPageMsgFmt
  case pdfPagePlaceholder
  case imageUnsupported
  case editorTooLargeReadOnly
  case editorReadOnlyFile
  case editorEditAnyway
  case editorSaveAsTitle
  case editorSaveAsEllipsis
  case editorPrettyJson
  case editorFind
  case editorWrap
  case editorMenuView
  case editorIncreaseFontFmt
  case editorDecreaseFontFmt
  case editorLineNumbers
  case editorWordWrap
  case editorMonospacedFont
  case editorEncoding
  case editorLineEndings
  case editorReplaceWith
  case editorReplace
  case editorStatusBarFmt
  case editorModified
  case toastInvalidJson
  case toastSaved
  case toastSaveFailedFmt
  case toastSavedAsFmt
  case toastSaveAsFailedFmt
  case archiveSummaryFmt
  case archiveUnsafeWarning
  case archiveExtractHereShort
  case archiveExtractSelectedFmt
  case archiveExtractToFolder

  // MARK: SettingsView / AgentFeedbackSheet / FtpServerEditor / DriveAccountEditor
  case settingsDeviceHeader
  case settingsDeviceName
  case settingsDeviceNamePlaceholder
  case settingsDeviceId
  case settingsDiagnosticsHeader
  case settingsDiagLogging
  case settingsDiagRecordingFmt
  case settingsDiagOffSavedFmt
  case toastDiagCopied
  case toastExportFailedFmt
  case settingsDiagFooter
  case modalClearDiagTitle
  case modalClearDiagMessage
  case modalClearDiagTarget
  case modalClearDiagConfirm
  case toastDiagCleared
  case settingsAgentFeedbackHeader
  case settingsSendFeedback
  case settingsConfigureFeedbackEmail
  case settingsAboutHeader
  case settingsAppRow
  case settingsAppValue
  case settingsVersionRow
  case settingsProjectGitHub
  case feedbackRecipientHeader
  case feedbackInvalidEmail
  case feedbackSubjectPrefixHintFmt
  case feedbackContentHeader
  case feedbackTitleOptional
  case feedbackDescPlaceholder
  case feedbackAttachmentsHeader
  case feedbackPickImages
  case feedbackIncludeRecentLogs
  case feedbackIncludeRecentLogsFooter
  case feedbackGmailShareHint
  case feedbackGmailPreShareNote
  case feedbackSendBtn
  case feedbackNavTitle
  case feedbackSentBanner
  case feedbackSavedDraftBanner
  case feedbackSendFailedBanner
  case feedbackNoMailAppBanner
  case toastFeedbackEmailCleared
  case toastFeedbackEmailSaved
  case toastFeedbackConfigureEmailFirst
  case toastFeedbackCopied
  case toastFeedbackNoMailClient
  case ftpServerHeader
  case ftpNameOptional
  case ftpHostOrIp
  case ftpPort
  case ftpRemoteFolderOptional
  case ftpLoginHeader
  case ftpAnonymous
  case ftpUsername
  case ftpPassword
  case ftpUtf8Names
  case ftpTestConnection
  case ftpAddServerTitle
  case ftpTestConnectedFmt
  case ftpTestFailedFmt
  case driveConnectedAccounts
  case toastDisconnectedFmt
  case driveSignInGoogle
  case driveOAuthHint
  case driveAdvancedOptions
  case driveCustomIdBadge
  case driveAccountLabel
  case driveCustomClientId
  case driveClientSecret
  case driveRedirectFmt
  case driveUsePastedToken
  case drivePasteTokenTitle
  case driveBackToGoogleSignIn
  case driveAddAccount
  case drivePasteHint
  case toastAddedFmt
  case driveVerifyFailedFmt
  case driveTokenNotFound
  case driveSignInCancelled
  case driveExportPlainText

  // MARK: Services / TransferView / PeerTransfer
  case peerEndpointBluetooth
  case peerEndpointNearby
  case peerBadgeBluetooth
  case peerBadgeNearbyP2p
  case peerBadgeHotspot
  case transferBadgeNearbyP2p
  case transferSendingToFmt
  case transferReceivingFromFmt
  case transferProgressFilesFmt
  case transferProgressShortFmt
  case transferNearbyDevices
  case transferDiscoverableSub
  case transferHiddenSub
  case transferDiscoverableLabel
  case transferLookingForPeers
  case actionForget
  case transferAddByIp
  case transferScanNetwork
  case transferServerTitle
  case transferServerIdleSub
  case transferServerA11y
  case transferShareRootFmt
  case transferAwdlHint
  case transferConfigAnon
  case transferConfigAuth
  case transferHttpPort
  case transferHttpPinOptional
  case transferFtpPort
  case transferFtpAnonLogin
  case transferFtpUsername
  case transferFtpPassword
  case transferShareRootLocal
  case transferShareRootReceived
  case conflictRename
  case conflictOverwrite
  case conflictSkip
  case approvalOn
  case approvalAutoAccept
  case transferSettingsTitle
  case transferWhenFileExists
  case transferRequireApproval
  case transferShareRootTitle
  case transferActivityLogFmt
  case transferClearLog
  case transferNoEvents
  case modalAddPeerTitle
  case modalAddPeerMsg
  case modalForgetPeerTitle
  case modalForgetPeerMsg
  case incomingOfferTitleFmt
  case incomingOfferDetailsFmt
  case sendSheetTitle
  case sendSheetSectionFmt
  case sendSheetLooking
  case sendSheetManualHeader
  case sendSheetScanThisNetwork
  case toastNoFilesHostOnWifi
  case toastConnectedReadyFmt
  case toastConnectedFmt
  case toastCouldntReadFilesFmt
  case toastReceivedIntoFmt
  case toastIncomingCancelled
  case toastIncomingEndedFmt
  case toastIncomingEnded
  case toastSendCancelled
  case toastSentFilesFmt
  case toastSentPartialFmt
  case toastSentBluetoothFmt
  case toastHttpServerFailedFmt
  case toastFtpServerFailedFmt
  case toastCouldntReachFmt
  case toastNoDevicesFound
  case toastFoundDevicesFmt
  case toastCouldntConnectFmt
  case toastCopiedUrlFmt
  case statusPreparingFiles
  case statusWaitingAcceptFmt
  case statusConnectingToFmt
  case statusSendingBluetooth

  // MARK: Activity Log
  case logHotspotReadyFmt
  case logDiscoverable
  case logHidden
  case logFoundOnGatewayFmt
  case logCouldntStartHttpFmt
  case logAnnouncedToHostFmt
  case logAnnounceFailedFmt
  case logHotspotActiveFmt
  case logHotspotGone
  case logPeerAnnouncedFmt
  case logPeerAnnouncedHotspotFmt
  case logVerifiedPeerFmt
  case logAnnouncedNoReplyFmt
  case logReceivingBluetoothFmt
  case logBluetoothCompleteFmt
  case logBluetoothCancelledFmt
  case logBluetoothFailedFmt
  case logStartingHttpFmt
  case logHttpListeningFmt
  case logHttpStopped
  case logHttpStartedFmt
  case logUploaded
  case logDownloaded
  case logPeerOfferedFmt
  case logPeerDeclinedFmt
  case logReceivingFromFmt
  case logReceivedFileFmt
  case logTransferCompleteFmt
  case logTransferEndedFmt
  case logFtpNotReadyNoModel
  case logFtpNotReadyStarting
  case logStartingFtpFmt
  case logAnnouncedReceiverFmt
  case logBleLinkFailedFmt
  case logSendFailedFmt
  case logSentSummaryFmt
  case logSentBluetoothSummaryFmt
  case logBluetoothSendFailedFmt
  case errCouldNotAnnounceFmt

  // MARK: TransferUI (BLE / HotspotJoin / HotspotDirect / QrScanner)
  case bleErrPeerNotFoundFmt
  case bleErrLinkFailedFmt
  case bleErrTimedOutFmt
  case bleErrBusyFmt
  case bleErrNoResponseFmt
  case bleErrMissingPermFmt
  case bleErrDeclinedFmt
  case bleErrLohsFailed
  case bleErrRemotePerm
  case bleErrRemoteBusy
  case bleErrRemoteCancelled
  case bleErrNegotiationFmt
  case bleErrUnsupportedPair
  case bleErrNotReady
  case bleErrTurnOnFmt
  case bleErrTurnedOff
  case bleErrUnableConnect
  case bleErrDisconnected
  case bleErrServiceMissing
  case bleErrCharsIncomplete
  case bleErrL2capUnavailable
  case bleErrUnexpectedHandshakeFmt
  case bleErrUnexpectedHotspotFmt
  case bleStepConnect
  case bleStepApproval
  case bleStepL2capOpen
  case bleStepWrite
  case bleStepHotspotStartup
  case bleBannerPoweredOff
  case bleBannerUnauthorized
  case blePhaseConnectingFmt
  case blePhaseWaitingAcceptFmt
  case blePhaseFallbackHotspotFmt
  case blePhaseStartingHotspotFmt
  case bleOfferTitleFmt
  case bleOfferSubtitleFmt
  case bleOfferExpiresFmt
  case hotspotJoinTitle
  case hotspotJoinWifiFmt
  case hotspotOtherPhone
  case hotspotSender
  case hotspotHostFallback
  case hotspotSubSenderFmt
  case hotspotSubReceiverCountFmt
  case hotspotSubReceiverFmt
  case hotspotSubQr
  case hotspotNetworkSsid
  case hotspotPassword
  case hotspotCopied
  case hotspotCopyPassword
  case hotspotAutoCopiedHint
  case hotspotFastestWays
  case hotspotStep1Camera
  case hotspotStep2SettingsFmt
  case hotspotWaitingWifi
  case hotspotWaitingWifiSub
  case hotspotJoinedWaitingFmt
  case hotspotJoinedConnectingFmt
  case hotspotVerifyingLink
  case hotspotReadyReceiveFmt
  case hotspotAnnouncedSubFmt
  case hotspotCouldntConnectYet
  case hotspotCopyAndSettings
  case hotspotRetryConnection
  case hotspotJoinedConnectNow
  case hotspotTimeoutAnnouncedFmt
  case hotspotTimeoutJoinFmt
  case hotspotDeferReturnToFiles
  case hotspotRetryingNearby
  case hotspotStillRetryingFmt
  case hotspotStartingServerRetry
  case hotspotHostNotAnsweringFmt
  case hotspotLookingRetry
  case hotspotNoHostRespondedFmt
  case hotspotDirectTitle
  case hotspotQrWifi
  case hotspotQrFiles
  case hotspotQrBrowser
  case hotspotQrModeLabel
  case hotspotActiveFmt
  case hotspotWaitingInterface
  case hotspotReachablePortFmt
  case hotspotStartingReceiver
  case hotspotTurnOnHint
  case hotspotFilesQrHint
  case hotspotBrowserQrHint
  case hotspotJoinSsidFmt
  case hotspotGuideStep1
  case hotspotGuideStep2Fmt
  case hotspotGuideStep3
  case hotspotEditInfo
  case hotspotSetupTitle
  case hotspotSetupHint
  case hotspotSsidLabel
  case hotspotSsidMatchesHint
  case hotspotWifiPasswordLabel
  case hotspotPasswordPlaceholder
  case a11yHidePassword
  case a11yShowPassword
  case hotspotSaveShowQr
  case hotspotCopyUrl
  case hotspotJoinedDevices
  case hotspotJoinedEmptyIdle
  case hotspotJoinedEmptyWaiting
  case hotspotIphoneTipTitle
  case hotspotIphoneTipBody
  case hotspotScanQrInstead
  case qrDefaultTitle
  case qrModeWifiHotspot
  case qrModeDeviceAddress
  case a11yTorchOff
  case a11yTorchOn
  case qrPreparingCamera
  case qrPointAtCode
  case qrCameraOffTitle
  case qrCameraOffMsg
  case qrOpenSettings
  case qrCameraUnavailableTitle
  case qrCameraUnavailableMsg
  case qrPhotoBtn
  case qrClipboardNoText
  case qrHideManual
  case qrEnterManually
  case qrConnectionType
  case qrSsidPlaceholder
  case qrPasswordPlaceholder
  case qrWpa3Toggle
  case qrContinueGuide
  case qrAddressPlaceholder
  case qrConnectAddress
  case qrCouldntLoadImage
  case qrNoCodeFound
  case qrUnrecognized

  // MARK: HTTP WebUI & /browse
  case webPcCompanion
  case webLock
  case webUploadFiles
  case webUploadFolder
  case webNewFolder
  case webDownloadZip
  case webRefresh
  case webSelectAll
  case webColName
  case webColSize
  case webColModified
  case webFolderEmpty
  case webFolderEmptyDrop
  case webDropPrompt
  case webUploads
  case webMinimize
  case webEnterPin
  case webEnterPinDesc
  case webUnlock
  case webErrEnterPin
  case webErrTooManyAttempts
  case webErrIncorrectPin
  case webErrNetwork
  case webErrNetworkPhone
  case webErrRequestFailed
  case webHome
  case webDownloadAsZip
  case webDownload
  case webActions
  case webErrNameEmpty
  case webErrNameInvalid
  case webRenamedTo
  case webDeleteTitle
  case webDeleteConfirmSingle
  case webDeleteConfirmMulti
  case webDeletedOne
  case webDeletedMany
  case webFolderCreated
  case webItemsCount
  case webErrReadOnly
  case webNetworkErrorShort
  case webUploadedOne
  case webUploadedMany
  case webFailedSuffix
  case webUploadingProgress
  case webUploadedSummary
  case webWaiting
  case webCanceled
  case webFailedPrefix
  case webDropToPrefix
  case webErrDropRead
  case webBrowseDownloadFolder
  case webBrowseFullUi
  case webBrowseParentFolder
  case webBrowseDownloadLink
  case webErrAlreadyExists
  case webErrAccessDenied
  case webErrNotAFolder
  case webErrNoSpace
  case webErrNoFiles
  case webErrNotFound
  case webErrNotEmpty
  case webErrTooLarge
  case netErrClosed
  case netErrTimeout
  case netErrLineTooLong
  case netErrConnectFailedFmt
  case netErrLocalNetworkDenied
  case ftpErrTlsRequiredFmt
  case ftpErrSshPort
  case a11yQrCode
  case qrUnavailable
  case hotspotAndroidFallback

  // MARK: Photos / Gallery / Media Editors
  case galleryPhotos
  case gallerySeeAll
  case galleryHomeSubtitleNotDetermined
  case galleryHomeSubtitleLimitedFmt
  case galleryHomeSubtitleCountFmt
  case galleryHomeSubtitleDenied
  case galleryEmptyTitle
  case galleryEmptyMsg
  case galleryFilterAll
  case galleryFilterPhotos
  case galleryFilterVideos
  case galleryGroupBy
  case galleryGroupDay
  case galleryGroupMonth
  case galleryGroupYear
  case galleryGroupPlace
  case galleryGroupAlbum
  case galleryDensityTitle
  case galleryDensityLarge
  case galleryDensityMedium
  case galleryDensitySmall
  case galleryVideoSortRecent
  case galleryVideoSortLargest
  case galleryVideoSortLongest
  case galleryToday
  case galleryYesterday
  case galleryNoLocation
  case galleryNearCoordsFmt
  case gallerySeeAllCountFmt
  case galleryRenamePlace
  case galleryPlaceNamePlaceholder
  case galleryPermTitle
  case galleryPermBody
  case galleryPermContinue
  case galleryPermPickInstead
  case galleryPermDeniedTitle
  case galleryPermDeniedBody
  case galleryPermOpenSettings
  case galleryPermPickPhotos
  case galleryLimitedBannerFmt
  case galleryManage
  case gallerySelectMorePhotos
  case galleryAllowFullAccess
  case galleryEdit
  case gallerySaveToPhotos
  case galleryImportFromPhotos
  case gallerySendSourceTitleFmt
  case gallerySendSourceFiles
  case gallerySendSourceFilesSub
  case gallerySendSourcePhotos
  case gallerySendSourcePhotosSub
  case galleryExportOptionsTitle
  case galleryFormatOriginal
  case galleryFormatCompatible
  case galleryFormatOriginalSub
  case galleryFormatCompatibleSub
  case galleryLocationKept
  case galleryLocationRemoved
  case galleryRemoveLocation
  case galleryIncludeLiveVideo
  case galleryPreparingItemsFmt
  case galleryDownloadingCloudFmt
  case galleryKeepFilesOpen
  case gallerySavedToPhotosFmt
  case galleryOnlyMediaCanSave
  case galleryNotEnoughSpaceFmt
  case galleryDestPhotosSub
  case galleryItemUnavailable
  case galleryCloudOffline
  case galleryDetailsResolution
  case galleryDetailsDuration
  case galleryDetailsLocation
  case galleryDetailsCaptured
  case galleryEditSaveCopy
  case galleryEditSaveOverwrite
  case galleryEditSaveOverwriteSub
  case galleryEditLivePhotoNotice
  case galleryEditRotate
  case galleryEditFlip
  case galleryEditCrop
  case galleryEditTrim
  case galleryEditCut
  case galleryEditClearCut
  case galleryEditMute
  case galleryEditUnmute
  case galleryEditAspectFree
  case galleryEditAspectOriginal
  case galleryEditActualCutFmt
  case galleryEditKeyframesAligned
  case galleryEditCropReencodeNote
  case galleryEditClipTooShort
  case galleryEditVideoUnsupported
  case galleryEditDiscardTitle
  case galleryEditDiscardMsg
  case galleryEditSavedCopy
  case galleryEditSaved
  case galleryEditFailedFmt
  case settingsPhotosHeader
  case settingsPhotosShowOnHome
  case settingsPhotosDefaultGroup
  case settingsPhotosExportFormat
  case settingsPhotosRemoveLocation
  case settingsPhotosIncludeLiveVideo
  case settingsPhotosOnlinePlaces
  case settingsPhotosOnlinePlacesSub
  case settingsPhotosOfflineHint
  case galleryErrNoItemsSelected
  case galleryErrDecodeFailed
  case galleryErrEncodeFailed
  case galleryErrVideoExportUnavailable
  case galleryErrVideoExportFailed
  case galleryErrNoEditsToApply
  case galleryEditKeyframesUnavailable

  // MARK: iCloud Server
  case serverICloudTitle
  case serverICloudSubtitle
  case modalAddServerICloudSub
  case icloudSignInTitle
  case icloudReauthTitle
  case icloudAccountNamePlaceholder
  case icloudAppleId
  case icloudPassword
  case icloudPasswordNotSaved
  case icloudRegion
  case icloudRegionAuto
  case icloudRegionGlobal
  case icloudRegionChina
  case icloudSigningIn
  case icloudContinue
  case icloud2faTitle
  case icloud2faPushHint
  case icloud2faChinaSwitchHint
  case icloud2faSmsHintFmt
  case icloud2faCode
  case icloudVerify
  case icloudResendPush
  case icloudUseSms
  case icloudSelectPhone
  case icloudAdpTitle
  case icloudAdpDesc
  case icloudApprovePcsAction
  case icloudWebAccessDisabled
  case icloudFido2Unsupported
  case icloudInvalidCredentials
  case icloudInvalid2faCode
  case icloudSessionExpired
  case icloudPhotosReadOnly
  case icloudRootReadOnly
  case icloudEmptyFileUnsupported
  case icloudUntrustedHost
  case icloudSharedAlbumsLoadFailed
  case icloudSharedAlbumsLoadFailedMsg
  case toastAddedICloudFmt
  case toastSignedInICloudFmt
  case modalRemoveICloudTitle
  case modalRemoveICloudMessage
  case deleteBodyICloud
  case icloudReauthAction
  case icloudServiceUnavailable
  case icloudRequestFailedFmt
  case icloudUnexpectedResponse
  case icloudUploadDiskSpaceFmt
  case icloudPcsApprovedFmt
}

/// Thread-safe localization lookup engine with instant MainActor SwiftUI updates.
public enum L10n {
  private static let lock = NSLock()
  private static var _choice: AppLanguage = .system
  private static var _resolved: ResolvedLanguage = AppLanguage.resolve(.system)

  public static var currentChoice: AppLanguage {
    lock.withLock { _choice }
  }

  public static var currentLanguage: ResolvedLanguage {
    lock.withLock { _resolved }
  }

  /// Sets the active language preference and notifies `L10nStore.shared` immediately.
  public static func setLanguage(
    _ choice: AppLanguage,
    preferredLanguages: [String] = Locale.preferredLanguages
  ) {
    let resolved = AppLanguage.resolve(choice, preferredLanguages: preferredLanguages)
    lock.withLock {
      _choice = choice
      _resolved = resolved
    }
    if Thread.isMainThread {
      MainActor.assumeIsolated {
        L10nStore.shared.sync(choice: choice, resolved: resolved)
      }
    } else {
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          L10nStore.shared.sync(choice: choice, resolved: resolved)
        }
      }
    }
  }

  public static func tr(_ key: L10nKey, lang: ResolvedLanguage? = nil) -> String {
    let target = lang ?? currentLanguage
    return table(for: target)[key] ?? enTable[key] ?? key.rawValue
  }

  public static func fmt(_ key: L10nKey, _ args: CVarArg..., lang: ResolvedLanguage? = nil)
    -> String
  {
    let target = lang ?? currentLanguage
    let template = tr(key, lang: target)
    return String(format: template, locale: target.locale, arguments: args)
  }

  public static func table(for lang: ResolvedLanguage) -> [L10nKey: String] {
    switch lang {
    case .zh: return zhTable
    case .en: return enTable
    case .ja: return jaTable
    }
  }

  // MARK: - English (en)

  private static let enTable: [L10nKey: String] = [
    // Common
    .ok: "OK",
    .cancel: "Cancel",
    .close: "Close",
    .done: "Done",
    .save: "Save",
    .delete: "Delete",
    .remove: "Remove",
    .rename: "Rename",
    .copy: "Copy",
    .cut: "Cut",
    .paste: "Paste",
    .create: "Create",
    .add: "Add",
    .connect: "Connect",
    .disconnect: "Disconnect",
    .retry: "Retry",
    .clear: "Clear",
    .export: "Export",
    .share: "Share",
    .open: "Open",
    .send: "Send",
    .sendEllipsis: "Send…",
    .accept: "Accept",
    .decline: "Decline",
    .select: "Select",
    .all: "All",
    .none: "None",
    .more: "More",
    .info: "Info",
    .reset: "Reset",
    .go: "Go",
    .folder: "Folder",
    .file: "file",
    .unknown: "Unknown",
    .on: "On",
    .off: "Off",
    .toggle: "Toggle",
    .live: "Live",
    .running: "Running",
    .workingEllipsis: "Working…",
    .loadingEllipsis: "Loading…",
    .searchingEllipsis: "Searching…",
    .calculatingEllipsis: "Calculating…",
    .preparingEllipsis: "Preparing…",
    .connectingEllipsis: "Connecting…",
    .scanningEllipsis: "Scanning…",
    .testingEllipsis: "Testing…",
    .verifyingEllipsis: "Verifying…",
    .signingInEllipsis: "Signing in…",
    .cancelled: "Cancelled",
    .readOnly: "Read-only",
    .readOnlyLower: "read-only",
    .root: "Root",
    .onMyIphone: "On My iPhone",
    .receivedLabel: "Received",

    // Language Selector
    .settingsLanguageHeader: "Language",
    .langSystemDefault: "System Default",
    .settingsLanguageHint: "Applies immediately across the app and built-in HTTP web UI.",

    // Main Tabs
    .tabBrowse: "Browse",
    .tabTransfer: "Transfer",
    .tabSettings: "Settings",

    // Core
    .opMoving: "Moving",
    .opCopying: "Copying",
    .opDeleting: "Deleting",
    .opCompressing: "Compressing",
    .opExtracting: "Extracting",
    .opImporting: "Importing",
    .opPreparing: "Preparing",
    .opSaving: "Saving",
    .opExportingFmt: "Exporting %@",
    .opMovedVerb: "Moved",
    .opCopiedVerb: "Copied",
    .opDeletedVerb: "Deleted",
    .errCannotMoveIntoSelfFmt: "Cannot move \"%@\" into itself",
    .errCannotCopyIntoSelfFmt: "Cannot copy \"%@\" into itself",
    .errFileNameEmpty: "File name cannot be empty",
    .errInvalidFileName: "Invalid file name",
    .errInvalidFolderName: "Invalid folder name",
    .errFileNameSlashes: "File name cannot contain slashes",
    .errFileNameInvalidChars: "File name contains invalid characters",
    .errFileNameTooLongFmt: "File name is too long (max %d bytes)",
    .incomingSummaryItemOne: "1 item",
    .incomingSummaryItemsFmt: "%d items",
    .incomingSummaryFolderOne: "1 folder",
    .incomingSummaryFoldersFmt: "%d folders",
    .incomingQuickCurrentFmt: "Current: %@",
    .incomingSavedSingleFmt: "Saved %@ to %@",
    .incomingSavedSingleFailedFmt: "Saved %@ to %@ (%d failed)",
    .incomingSavedMultiFmt: "Saved %d items to %@",
    .incomingSavedMultiFailedFmt: "Saved %d items to %@ (%d failed)",
    .incomingSaveFailedFmt: "Failed to save: %@",
    .incomingNothingSaved: "Nothing saved",
    .vfsNotFoundFmt: "Not found: %@",
    .vfsAlreadyExistsFmt: "Already exists: %@",
    .vfsNotADirectoryFmt: "Not a directory: %@",
    .vfsIsADirectoryFmt: "Is a directory: %@",
    .vfsNotEmptyFmt: "Directory not empty: %@",
    .vfsInvalidNameFmt: "Invalid name: %@",
    .vfsAccessDeniedFmt: "Access denied: %@",
    .vfsPathTraversalFmt: "Path escapes the shared root: %@",
    .vfsReadOnly: "This location is read-only",
    .vfsUnsupportedFmt: "Unsupported: %@",
    .hotspotPassEmpty: "Enter the Wi-Fi Password from Settings ▸ Personal Hotspot.",
    .hotspotPassTooShort: "Wi-Fi passwords must be at least 8 characters.",
    .hotspotPassTooLong: "Wi-Fi passwords can be at most 63 characters.",
    .hotspotPassInvalidChars:
      "Use only standard ASCII letters, numbers and symbols (no emoji or accents).",

    // AppModel
    .toastCouldntOpenFmt: "Couldn't open %@",
    .toastUnavailableFmt: "%@ is unavailable: %@",
    .toastMountedFmt: "Mounted %@",
    .toastCouldNotMountFmt: "Could not mount folder: %@",
    .toastRemovedFromFavorites: "Removed from Favorites",
    .toastAddedToFavorites: "Added to Favorites",
    .toastAnotherOpRunning: "Another operation is running",
    .toastAlreadyExistsFmt: "Already exists: %@",
    .toastCreatedFmt: "Created %@",
    .toastExtractedToFolderFmt: "Extracted %d item(s) to %@",
    .toastExtractedFmt: "Extracted %d item(s)",
    .opSummaryBaseOneFmt: "%@ %d item",
    .opSummaryBaseManyFmt: "%@ %d items",
    .opSummarySkippedFmt: ", skipped %d",
    .opSummaryFailedFmt: ", %d failed: %@",

    // LuminousDesignSystem
    .storageUsedCaps: "USED",
    .deleteBodyDrive: "Items are moved to the Google Drive trash.",
    .deleteBodyPermanent: "This action cannot be undone.",
    .deleteFolderTitle: "Delete Folder?",
    .deleteFileTitle: "Delete File?",
    .deleteItemsTitleFmt: "Delete %d Items?",
    .deleteItemsConfirmFmt: "Delete %d Items",
    .deleteMoreFmt: " +%d more",
    .deleteSelectedItemsFmt: "%d selected items",
    .deleteItemsCountSizeFmt: "%d items · %@",
    .deleteItemsSelectedFmt: "%d items selected",

    // RootView / HomeView / FavoritesView
    .statusServerLive: "Server Live",
    .statusBleReady: "BLE Ready",
    .statusHidden: "Hidden",
    .a11yTransferStatus: "Transfer status",
    .storageUsageSummaryFmt: "%@ of %@ · %@ free",
    .storageTapToBrowse: "Tap to browse local storage",
    .legendUsed: "Used",
    .legendLocal: "Local",
    .legendReceived: "Received",
    .quickNewFolder: "New Folder",
    .quickImport: "Import",
    .quickAddServer: "Add Server",
    .quickUsbMount: "USB / Mount",
    .sectionFavorites: "Favorites",
    .favoritesManage: "Manage",
    .favoritesEmptyTitle: "No favorites yet",
    .favoritesEmptySubtitle: "Star any folder in Browse for instant access.",
    .favoritesRestoreDefaults: "Restore Defaults",
    .favoritesReceivedSubtitle: "/Received · Incoming transfers",
    .sectionServers: "Servers",
    .serversConnectedCountFmt: "%d Connected",
    .serverDriveSubtitle: "Connect account",
    .serverCloudBadge: "Cloud",
    .serverFtpTitle: "FTP Server",
    .serverFtpSubtitle: "Add host or NAS",
    .actionRemoveAccount: "Remove Account",
    .actionEditServer: "Edit Server",
    .actionDeleteServer: "Delete Server",
    .actionUnmount: "Unmount",
    .sectionExternal: "External",
    .externalMountedSubtitle: "Mounted folder · USB / SMB / iCloud",
    .externalAddFolderOrUsb: "Add Folder or USB Drive…",
    .externalFooterHint:
      "Folders from Files, iCloud Drive, SMB shares and USB OTG drives stay mounted across launches.",
    .modalNewFolderTitle: "New Folder",
    .modalNewFolderInFmt: "Create a folder in %@.",
    .modalFolderNamePlaceholder: "Folder name",
    .modalNewFolderDefault: "New Folder",
    .modalAddServerTitle: "Add Server",
    .modalAddServerMessage: "Connect remote storage directly into Files.",
    .modalAddServerFtpSub: "Connect to a local NAS or remote FTP host",
    .modalAddServerDriveSub: "Sign in with OAuth or paste a token",
    .modalRenameFavoriteTitle: "Rename Favorite",
    .modalNamePlaceholder: "Name",
    .modalRemoveFavoriteTitle: "Remove Favorite?",
    .modalRemoveFavoriteMessage: "This only removes the shortcut; your files are untouched.",
    .modalUnmountTitle: "Unmount External Folder?",
    .modalUnmountMessage: "Your files remain intact on the original drive or share.",
    .modalUnmountSubtitle: "External mounted location",
    .toastUnmountedFmt: "Unmounted %@",
    .modalDeleteFtpTitle: "Delete FTP Server?",
    .modalDeleteFtpMessage: "Saved credentials for this server will be removed from this device.",
    .toastRemovedFmt: "Removed %@",
    .modalRemoveDriveTitle: "Remove Google Drive?",
    .modalRemoveDriveMessage:
      "This disconnects the account from Files without affecting cloud files.",
    .toastImportedToReceivedFmt: "Imported %d item(s) to Received",
    .actionMoveUp: "Move Up",
    .actionMoveDown: "Move Down",
    .actionRemoveFromFavorites: "Remove from Favorites",
    .actionAddToFavorites: "Add to Favorites",
    .favoritesEmptySheetTitle: "No Favorites",
    .favoritesEmptySheetSubtitle: "Star any folder or file in Browse for one-tap access.",
    .clipboardItemsMoveFmt: "%d item(s) to move",
    .clipboardItemsCopyFmt: "%d item(s) to copy",
    .clipboardPasteHere: "Paste Here",
    .clipboardPasteToReceived: "Paste to Received",

    // BrowserView / PropertiesSheet / DestinationPicker
    .sortName: "Name",
    .sortSize: "Size",
    .sortDate: "Date",
    .sortType: "Type",
    .sortSummaryFmt: "Sort: %@ %@",
    .sortByTitle: "Sort by",
    .sortAscending: "Ascending",
    .sortFoldersFirst: "Folders First",
    .sortShowHidden: "Show Hidden Files",
    .searchInFolderPlaceholder: "Search in this folder",
    .a11ySearchFolder: "Search folder",
    .selectedCountFmt: "%d selected",
    .actionInvert: "Invert",
    .actionCopyToEllipsis: "Copy To…",
    .actionMoveToEllipsis: "Move To…",
    .actionShareEllipsis: "Share…",
    .toastCutItemsFmt: "%d item(s) cut — open a folder and Paste",
    .toastCopiedItemsFmt: "%d item(s) copied — open a folder and Paste",
    .toastCopiedNameFmt: "Copied %@",
    .toastCutNameFmt: "Cut %@",
    .toastRenamedToFmt: "Renamed to %@",
    .toastImportedFmt: "Imported %d item(s)",
    .browserResultsCountFmt: "%d result(s)",
    .browserItemOne: "1 item",
    .browserItemsCountFmt: "%d items",
    .emptyLocationUnavailable: "Location unavailable",
    .emptyLocationUnavailableMsg: "Reconnect the drive or verify server settings.",
    .emptyCouldntLoadFolder: "Couldn't load folder",
    .emptyNoResults: "No results",
    .emptyNoResultsMsg: "Try a different filename or clear the filter.",
    .emptyFolderTitle: "Empty folder",
    .emptyFolderMsg: "Create a folder or file to get started.",
    .actionNewFile: "New File",
    .actionImportFiles: "Import Files",
    .a11yListView: "List view",
    .a11yGridView: "Grid view",
    .dockMove: "Move",
    .dockArchive: "Archive",
    .dockCopyTo: "Copy To",
    .actionCompressZip: "Compress to ZIP",
    .actionExtractHere: "Extract Here",
    .actionExportAs: "Export As",
    .actionSendToDeviceEllipsis: "Send to Device…",
    .actionProperties: "Properties",
    .modalNewFileTitle: "New File",
    .modalFileNamePlaceholder: "File name",
    .modalOpenInTextEditor: "Open in text editor",
    .modalCompressMessageFmt: "%d item(s) will be archived in %@.",
    .modalArchiveNamePlaceholder: "Archive name",
    .modalCreateZip: "Create ZIP",
    .propertiesCopyPath: "Copy Path",
    .toastPathCopied: "Path copied",
    .propertiesLocationCaps: "LOCATION",
    .propertiesSizeTypeCaps: "SIZE · TYPE",
    .propertiesModifiedCaps: "MODIFIED",
    .propertiesKindCaps: "KIND",
    .propertiesRemoteIdCaps: "REMOTE ID",
    .propertiesChecksumsCaps: "CHECKSUMS",
    .checksumVerified: "Verified",
    .checksumMismatch: "Mismatch",
    .checksumVerifyPlaceholder: "Verify expected hash (MD5 or SHA-256)",
    .checksumCalculateBtn: "Calculate MD5 & SHA-256",
    .toastHashCopiedFmt: "%@ copied",
    .a11yCopyHashFmt: "Copy %@",
    .destLocations: "Locations",
    .destMoveTo: "Move To",
    .destCopyTo: "Copy To",
    .destNoSubfolders: "No subfolders here",
    .destMoveHere: "Move Here",
    .destCopyHere: "Copy Here",

    // SaveToFilesSheet
    .saveToFilesTitle: "Save to Files",
    .savingToFmt: "Saving to %@…",
    .saveRetryBtn: "Retry Save",
    .saveItemHeader: "Item to Save",
    .saveItemsHeader: "Items to Save",
    .saveItemsReadyFmt: "%d Items Ready to Save",
    .a11yRemoveItemFmt: "Remove %@",
    .saveDestinationHeader: "Destination",
    .saveBrowseLocationsHeader: "Browse Device & External",
    .saveBrowseLocalSub: "Browse folders or create a new folder",
    .saveExternalSub: "External folder / USB",
    .saveRemoteHint:
      "Configure FTP servers or Google Drive accounts in Browse > Servers to save directly to remote storage.",
    .saveFtpServersHeader: "FTP Servers",
    .toastCancelledWithCountFmt: "Cancelled (%d saved)",
    .saveErrorUnavailableFmt: "%@ is unavailable.",
    .saveErrorFailed: "Failed to save file(s).",
    .saveUseFolder: "Use Folder",
    .saveHere: "Save Here",
    .saveCreateFolderInFmt: "Create a new folder in %@.",
    .saveLocationUnavailableMsg: "Reconnect or reconfigure this location to save files here.",
    .saveConnectingToFmt: "Connecting to %@…",
    .saveLoadingFolders: "Loading folders…",
    .saveCouldntLoadFolders: "Couldn't load folders",
    .saveNoSubfoldersMsg: "Tap Save Here to save into this folder, or create a new subfolder.",

    // Viewers
    .viewerCantOpenFile: "Can't open file",
    .viewerOpeningFmt: "Opening %@…",
    .a11yQuickLook: "Quick Look",
    .viewerUnsavedTitle: "Unsaved Changes",
    .viewerDiscardMessageFmt: "Discard your edits to %@?",
    .viewerDiscardBtn: "Discard Changes",
    .viewerKeepEditingBtn: "Keep Editing",
    .pdfInvalid: "Invalid PDF",
    .pdfSearchPlaceholder: "Search in document",
    .pdfModeScroll: "Scroll",
    .pdfModePages: "Pages",
    .pdfGoToPageTitle: "Go to Page",
    .pdfGoToPageMsgFmt: "Enter a page number between 1 and %d.",
    .pdfPagePlaceholder: "Page",
    .imageUnsupported: "Unsupported image",
    .editorTooLargeReadOnly: "Showing first 2 MB (read-only).",
    .editorReadOnlyFile: "Read-only file.",
    .editorEditAnyway: "Edit Anyway",
    .editorSaveAsTitle: "Save As",
    .editorSaveAsEllipsis: "Save As…",
    .editorPrettyJson: "Pretty JSON",
    .editorFind: "Find",
    .editorWrap: "Wrap",
    .editorMenuView: "View",
    .editorIncreaseFontFmt: "Increase Font (%d pt)",
    .editorDecreaseFontFmt: "Decrease Font (%d pt)",
    .editorLineNumbers: "Line Numbers",
    .editorWordWrap: "Word Wrap",
    .editorMonospacedFont: "Monospaced Font",
    .editorEncoding: "Encoding",
    .editorLineEndings: "Line Endings",
    .editorReplaceWith: "Replace with",
    .editorReplace: "Replace",
    .editorStatusBarFmt: "Ln %d, Col %d · %d lines · %@ · %@",
    .editorModified: "Modified",
    .toastInvalidJson: "Invalid JSON",
    .toastSaved: "Saved",
    .toastSaveFailedFmt: "Save failed: %@",
    .toastSavedAsFmt: "Saved as %@",
    .toastSaveAsFailedFmt: "Save As failed: %@",
    .archiveSummaryFmt: "%d items · %@ total",
    .archiveUnsafeWarning: "Unsafe paths detected (Zip-Slip entries will be blocked)",
    .archiveExtractHereShort: "Here",
    .archiveExtractSelectedFmt: "Extract Selected (%d)",
    .archiveExtractToFolder: "Extract to Folder",

    // Settings / Feedback / FTP / Drive
    .settingsDeviceHeader: "Device",
    .settingsDeviceName: "Device Name",
    .settingsDeviceNamePlaceholder: "Device name",
    .settingsDeviceId: "Device ID",
    .settingsDiagnosticsHeader: "Diagnostics",
    .settingsDiagLogging: "Diagnostic Logging",
    .settingsDiagRecordingFmt: "Recording · %@",
    .settingsDiagOffSavedFmt: "Off · %@ saved",
    .toastDiagCopied: "Diagnostic logs copied",
    .toastExportFailedFmt: "Export failed: %@",
    .settingsDiagFooter:
      "Records local transfer, Bluetooth, and hotspot events (up to 1 MB) for troubleshooting. Passwords and tokens are automatically redacted.",
    .modalClearDiagTitle: "Clear Diagnostic Logs?",
    .modalClearDiagMessage: "This deletes all locally recorded transfer and network diagnostics.",
    .modalClearDiagTarget: "Diagnostic Log Bundle",
    .modalClearDiagConfirm: "Clear Logs",
    .toastDiagCleared: "Diagnostic logs cleared",
    .settingsAgentFeedbackHeader: "Agent Feedback",
    .settingsSendFeedback: "Send Feedback to Agent",
    .settingsConfigureFeedbackEmail: "Tap to configure email and send feedback",
    .settingsAboutHeader: "About",
    .settingsAppRow: "App",
    .settingsAppValue: "Files (MiniFile for iOS)",
    .settingsVersionRow: "Version",
    .settingsProjectGitHub: "Project on GitHub",
    .feedbackRecipientHeader: "Recipient Email",
    .feedbackInvalidEmail: "Please enter a valid email address",
    .feedbackSubjectPrefixHintFmt: "Subject automatically includes the %@: [%@] prefix.",
    .feedbackContentHeader: "Feedback",
    .feedbackTitleOptional: "Title (optional)",
    .feedbackDescPlaceholder:
      "Describe the issue (steps to reproduce, expected behavior, or suggestions)",
    .feedbackAttachmentsHeader: "Attachments (optional)",
    .feedbackPickImages: "Choose Image Attachments",
    .feedbackIncludeRecentLogs: "Attach recent ~10 min diagnostic logs",
    .feedbackIncludeRecentLogsFooter:
      "Logs stay in memory with zero routine disk writes; passwords and tokens are automatically redacted.",
    .feedbackGmailShareHint:
      "Recipient email copied — select Gmail in the share sheet, paste To:, and confirm Subject.",
    .feedbackGmailPreShareNote:
      "Without Apple Mail configured, feedback opens via the share sheet and copies the recipient email for you to paste into Gmail.",
    .feedbackSendBtn: "Send Feedback Email",
    .feedbackNavTitle: "Agent Feedback",
    .feedbackSentBanner: "Feedback sent.",
    .feedbackSavedDraftBanner: "Feedback saved as draft.",
    .feedbackSendFailedBanner: "Failed to send email. Please try again.",
    .feedbackNoMailAppBanner:
      "Could not open an email app. Please install Gmail or configure Apple Mail.",
    .toastFeedbackEmailCleared: "Feedback email cleared",
    .toastFeedbackEmailSaved: "Feedback email saved",
    .toastFeedbackConfigureEmailFirst: "Please configure a valid feedback email first",
    .toastFeedbackCopied: "Feedback copied to clipboard",
    .toastFeedbackNoMailClient: "No mail app found; feedback copied to clipboard",
    .ftpServerHeader: "Server",
    .ftpNameOptional: "Name (optional)",
    .ftpHostOrIp: "Host or IP",
    .ftpPort: "Port",
    .ftpRemoteFolderOptional: "Remote folder (optional)",
    .ftpLoginHeader: "Login",
    .ftpAnonymous: "Anonymous",
    .ftpUsername: "Username",
    .ftpPassword: "Password",
    .ftpUtf8Names: "UTF-8 file names",
    .ftpTestConnection: "Test Connection",
    .ftpAddServerTitle: "Add FTP Server",
    .ftpTestConnectedFmt: "Connected · %d item(s) in %@",
    .ftpTestFailedFmt: "Failed: %@",
    .driveConnectedAccounts: "Connected Accounts",
    .toastDisconnectedFmt: "Disconnected %@",
    .driveSignInGoogle: "Sign in with Google",
    .driveOAuthHint: "Sign in directly with Google OAuth 2.0 (PKCE). No client ID setup required.",
    .driveAdvancedOptions: "Advanced Options",
    .driveCustomIdBadge: "Custom ID",
    .driveAccountLabel: "Account label",
    .driveCustomClientId: "Custom iOS OAuth client ID (optional)",
    .driveClientSecret: "Client secret (optional)",
    .driveRedirectFmt: "Redirect: %@",
    .driveUsePastedToken: "Use pasted token / rclone config instead",
    .drivePasteTokenTitle: "Paste Token / rclone Config",
    .driveBackToGoogleSignIn: "Back to Google Sign-In",
    .driveAddAccount: "Add Account",
    .drivePasteHint:
      "Paste an access token, the JSON printed by `rclone authorize drive` / `minifile gdrive-auth`, or an rclone.conf [drive] section.",
    .toastAddedFmt: "Added %@",
    .driveVerifyFailedFmt: "Verification failed: %@",
    .driveTokenNotFound: "Couldn't find an access token in the pasted text.",
    .driveSignInCancelled: "Sign-in cancelled",
    .driveExportPlainText: "Plain text",

    // Services / TransferView / PeerTransfer
    .peerEndpointBluetooth: "Bluetooth",
    .peerEndpointNearby: "Nearby",
    .peerBadgeBluetooth: "Bluetooth",
    .peerBadgeNearbyP2p: "Nearby (no Wi-Fi needed)",
    .peerBadgeHotspot: "Hotspot",
    .transferBadgeNearbyP2p: "Nearby P2P",
    .transferSendingToFmt: "Sending to %@",
    .transferReceivingFromFmt: "Receiving from %@",
    .transferProgressFilesFmt: "%d/%d files · %@ of %@",
    .transferProgressShortFmt: "%d/%d · %@ of %@",
    .transferNearbyDevices: "Nearby Devices",
    .transferDiscoverableSub: "Discoverable via BLE, LAN & AWDL",
    .transferHiddenSub: "Hidden from nearby devices",
    .transferDiscoverableLabel: "Discoverable",
    .transferLookingForPeers:
      "Looking for nearby devices over Bluetooth, Wi-Fi and Nearby P2P… Open Files on the other phone — no QR or password needed.",
    .actionForget: "Forget",
    .transferAddByIp: "Add by IP",
    .transferScanNetwork: "Scan Network",
    .transferServerTitle: "HTTP & FTP Server",
    .transferServerIdleSub: "Share files via browser or FTP client",
    .transferServerA11y: "HTTP and FTP Server",
    .transferShareRootFmt: "Share root: %@",
    .transferAwdlHint: "Nearby iPhones can still connect directly over peer-to-peer Wi-Fi (AWDL).",
    .transferConfigAnon: "Anon",
    .transferConfigAuth: "Auth",
    .transferHttpPort: "HTTP Port",
    .transferHttpPinOptional: "HTTP PIN (optional)",
    .transferFtpPort: "FTP Port",
    .transferFtpAnonLogin: "FTP Anonymous Login",
    .transferFtpUsername: "FTP Username",
    .transferFtpPassword: "FTP Password",
    .transferShareRootLocal: "On My iPhone (/)",
    .transferShareRootReceived: "Received (/Received)",
    .conflictRename: "Rename",
    .conflictOverwrite: "Overwrite",
    .conflictSkip: "Skip",
    .approvalOn: "Approval On",
    .approvalAutoAccept: "Auto-Accept",
    .transferSettingsTitle: "Transfer Settings",
    .transferWhenFileExists: "When File Exists",
    .transferRequireApproval: "Require Approval",
    .transferShareRootTitle: "Share Root",
    .transferActivityLogFmt: "Activity Log (%d)",
    .transferClearLog: "Clear Log",
    .transferNoEvents: "No transfer events yet.",
    .modalAddPeerTitle: "Add Device by IP",
    .modalAddPeerMsg: "Enter IP:port (e.g. 192.168.1.20:8080) or a minifile:// URI.",
    .modalForgetPeerTitle: "Forget Device?",
    .modalForgetPeerMsg: "Remove this device from Nearby Devices until discovered again.",
    .incomingOfferTitleFmt: "%@ wants to send you files",
    .incomingOfferDetailsFmt: "%d file(s) · %@\nfrom %@",
    .sendSheetTitle: "Send to Device",
    .sendSheetSectionFmt: "Send %d item(s) to",
    .sendSheetLooking:
      "Looking for nearby phones over Wi-Fi, Nearby P2P, and Bluetooth… Keep MiniFile open on the other device.",
    .sendSheetManualHeader: "Manual Connection",
    .sendSheetScanThisNetwork: "Scan this network",
    .toastNoFilesHostOnWifi:
      "No Files host found on this Wi-Fi — join the Android hotspot first (scan its QR with Camera)",
    .toastConnectedReadyFmt: "Connected to %@ — ready to send or receive",
    .toastConnectedFmt: "Connected to %@",
    .toastCouldntReadFilesFmt: "Couldn't read the selected files: %@",
    .toastReceivedIntoFmt: "Received %d file(s) into Received/",
    .toastIncomingCancelled: "Incoming transfer cancelled",
    .toastIncomingEndedFmt: "Incoming transfer ended: %@",
    .toastIncomingEnded: "Incoming transfer ended",
    .toastSendCancelled: "Send cancelled",
    .toastSentFilesFmt: "Sent %d file(s) to %@",
    .toastSentPartialFmt: "Sent %d, %d failed: %@",
    .toastSentBluetoothFmt: "Sent %d file(s) to %@ via Bluetooth",
    .toastHttpServerFailedFmt: "HTTP server failed: %@",
    .toastFtpServerFailedFmt: "FTP server failed: %@",
    .toastCouldntReachFmt: "Couldn't reach %@: %@",
    .toastNoDevicesFound: "No devices found on this network",
    .toastFoundDevicesFmt: "Found %d device(s)",
    .toastCouldntConnectFmt: "Couldn't connect to %@: %@",
    .toastCopiedUrlFmt: "Copied %@",
    .statusPreparingFiles: "Preparing files…",
    .statusWaitingAcceptFmt: "Waiting for %@ to accept…",
    .statusConnectingToFmt: "Connecting to %@…",
    .statusSendingBluetooth: "Sending via Bluetooth…",

    // Activity Log
    .logHotspotReadyFmt: "Hotspot ready on %@: %@",
    .logDiscoverable: "Discoverable by nearby devices",
    .logHidden: "Hidden from nearby devices",
    .logFoundOnGatewayFmt: "Found %@ at %@:%d on hotspot gateway",
    .logCouldntStartHttpFmt: "Couldn't start HTTP receiver: %@",
    .logAnnouncedToHostFmt: "Announced receiver (:%d) to %@ at %@:%d",
    .logAnnounceFailedFmt: "Announce to %@ failed (%d/3): %@",
    .logHotspotActiveFmt: "Personal Hotspot active · %@/%d on %@",
    .logHotspotGone: "Personal Hotspot interface went away",
    .logPeerAnnouncedFmt: "Peer announced: %@ at %@:%d",
    .logPeerAnnouncedHotspotFmt: "Peer announced via Personal Hotspot: %@ at %@:%d",
    .logVerifiedPeerFmt: "Verified %@ at %@:%d",
    .logAnnouncedNoReplyFmt: "%@ announced but /api/peer/info at %@:%d did not answer",
    .logReceivingBluetoothFmt: "Receiving from %@ via Bluetooth…",
    .logBluetoothCompleteFmt: "Bluetooth transfer complete: %d file(s), %@ from %@",
    .logBluetoothCancelledFmt: "Bluetooth transfer from %@ cancelled",
    .logBluetoothFailedFmt: "Bluetooth transfer from %@ failed: %@",
    .logStartingHttpFmt: "Starting HTTP server on port %d…",
    .logHttpListeningFmt: "HTTP server listening on port %d",
    .logHttpStopped: "HTTP server stopped",
    .logHttpStartedFmt: "HTTP started on :%d",
    .logUploaded: "uploaded",
    .logDownloaded: "downloaded",
    .logPeerOfferedFmt: "%@ wants to send %d file(s)",
    .logPeerDeclinedFmt: "Declined transfer from %@",
    .logReceivingFromFmt: "Receiving from %@…",
    .logReceivedFileFmt: "Received %@ (%@)",
    .logTransferCompleteFmt: "Transfer complete: %d file(s), %@",
    .logTransferEndedFmt: "Transfer ended: %d file(s), %@",
    .logFtpNotReadyNoModel: "FTP server: not ready (no model)",
    .logFtpNotReadyStarting: "FTP server: not ready (already starting)",
    .logStartingFtpFmt: "Starting FTP server on port %d…",
    .logAnnouncedReceiverFmt: "Announced receiver (:%d) to %@:%d",
    .logBleLinkFailedFmt: "BLE link to %@ failed: %@",
    .logSendFailedFmt: "Send to %@ failed: %@",
    .logSentSummaryFmt: "Sent %d file(s), %@ to %@",
    .logSentBluetoothSummaryFmt: "Sent %d file(s), %@ to %@ via Bluetooth L2CAP",
    .logBluetoothSendFailedFmt: "Bluetooth send to %@ failed: %@",
    .errCouldNotAnnounceFmt: "Could not announce to %@",

    // TransferUI
    .bleErrPeerNotFoundFmt: "%@ is no longer in Bluetooth range",
    .bleErrLinkFailedFmt: "Bluetooth link failed: %@",
    .bleErrTimedOutFmt: "Bluetooth %@ timed out",
    .bleErrBusyFmt: "%@ is busy with another transfer",
    .bleErrNoResponseFmt: "%@ did not respond in time",
    .bleErrMissingPermFmt: "%@ is missing hotspot permissions",
    .bleErrDeclinedFmt: "%@ declined the transfer",
    .bleErrLohsFailed:
      "The Android device couldn't start its hotspot (turn off system hotspot or check Wi-Fi)",
    .bleErrRemotePerm: "The other device denied Nearby Wi-Fi / Location permission",
    .bleErrRemoteBusy: "The other device is busy",
    .bleErrRemoteCancelled: "Cancelled by the other device",
    .bleErrNegotiationFmt: "Hotspot negotiation error (%@)",
    .bleErrUnsupportedPair: "Nearby iPhones connect directly over Wi-Fi / AWDL without a hotspot",
    .bleErrNotReady: "Bluetooth is not ready",
    .bleErrTurnOnFmt: "Turn on Bluetooth to connect to %@",
    .bleErrTurnedOff: "Bluetooth turned off",
    .bleErrUnableConnect: "Unable to connect",
    .bleErrDisconnected: "Disconnected",
    .bleErrServiceMissing: "MiniFile BLE service missing",
    .bleErrCharsIncomplete: "BLE characteristics incomplete",
    .bleErrL2capUnavailable: "L2CAP channel unavailable",
    .bleErrUnexpectedHandshakeFmt: "Unexpected handshake reply from %@",
    .bleErrUnexpectedHotspotFmt: "Unexpected hotspot response from %@",
    .bleStepConnect: "connect",
    .bleStepApproval: "approval",
    .bleStepL2capOpen: "L2CAP open",
    .bleStepWrite: "write",
    .bleStepHotspotStartup: "hotspot startup",
    .bleBannerPoweredOff: "Turn on Bluetooth to auto-discover nearby Android hotspot devices.",
    .bleBannerUnauthorized:
      "Bluetooth access is off — enable Bluetooth in Settings to discover nearby devices.",
    .blePhaseConnectingFmt: "Connecting to %@ via Bluetooth…",
    .blePhaseWaitingAcceptFmt: "Waiting for %@ to accept…",
    .blePhaseFallbackHotspotFmt: "Bluetooth link unavailable — starting hotspot on %@…",
    .blePhaseStartingHotspotFmt: "Starting hotspot on %@…",
    .bleOfferTitleFmt: "%@ wants to send %d file(s)",
    .bleOfferSubtitleFmt: "%@ · via Bluetooth / Wi-Fi — no QR or password",
    .bleOfferExpiresFmt: "Expires in %ds",
    .hotspotJoinTitle: "Join Hotspot",
    .hotspotJoinWifiFmt: "Join Wi-Fi “%@”",
    .hotspotOtherPhone: "the other phone",
    .hotspotSender: "sender",
    .hotspotHostFallback: "the host",
    .hotspotSubSenderFmt: "Connect to %@'s temporary hotspot — transfer starts automatically.",
    .hotspotSubReceiverCountFmt: "Connect to receive %d file(s) (%@) from %@.",
    .hotspotSubReceiverFmt: "Connect to %@'s temporary hotspot to receive files into Received/.",
    .hotspotSubQr: "Join this hotspot, then return to Files — host discovery runs automatically.",
    .hotspotNetworkSsid: "Network (SSID)",
    .hotspotPassword: "Password",
    .hotspotCopied: "Copied",
    .hotspotCopyPassword: "Copy Password",
    .hotspotAutoCopiedHint:
      "Password auto-copied — just Paste in Settings ▸ Wi-Fi, or point iPhone Camera at the Android QR for 1-tap join without typing",
    .hotspotFastestWays: "Fastest Ways to Join",
    .hotspotStep1Camera:
      "Open Camera and point it at the Wi-Fi QR code on the other phone's screen for 1-tap join, then switch back to Files.",
    .hotspotStep2SettingsFmt:
      "Or open Settings ▸ Wi-Fi, join %@, Paste the copied password, and return to Files.",
    .hotspotWaitingWifi: "Waiting for Wi-Fi connection…",
    .hotspotWaitingWifiSub:
      "Keep Files open in background — transfer resumes automatically once joined.",
    .hotspotJoinedWaitingFmt: "Joined Wi-Fi (%@) — waiting for %@…",
    .hotspotJoinedConnectingFmt: "Joined Wi-Fi (%@) — connecting…",
    .hotspotVerifyingLink: "Verifying MiniFile peer link…",
    .hotspotReadyReceiveFmt: "Ready to Receive (%@)",
    .hotspotAnnouncedSubFmt: "Announced to %@ — incoming files will land in Received/.",
    .hotspotCouldntConnectYet: "Couldn't connect yet",
    .hotspotCopyAndSettings: "Copy Password & Open Settings",
    .hotspotRetryConnection: "Retry Connection",
    .hotspotJoinedConnectNow: "I've Joined Wi-Fi — Connect Now",
    .hotspotTimeoutAnnouncedFmt:
      "Joined %@, but no transfer started yet. Tap Retry Connection.",
    .hotspotTimeoutJoinFmt: "Timed out waiting to join %@. Tap Connect Now to retry.",
    .hotspotDeferReturnToFiles: "Return to Files to start the transfer.",
    .hotspotRetryingNearby: "Retrying automatically — keep both phones nearby.",
    .hotspotStillRetryingFmt: "%@ — still retrying.",
    .hotspotStartingServerRetry: "Starting the transfer server — retrying every second.",
    .hotspotHostNotAnsweringFmt:
      "Joined Wi-Fi (%@), but %@ isn't answering yet — still retrying.",
    .hotspotLookingRetry: "Looking for Files on this hotspot — retrying.",
    .hotspotNoHostRespondedFmt:
      "Joined Wi-Fi (%@), but no Files host responded yet — still retrying.",
    .hotspotDirectTitle: "Hotspot Direct",
    .hotspotQrWifi: "Wi-Fi QR",
    .hotspotQrFiles: "Files QR",
    .hotspotQrBrowser: "Browser",
    .hotspotQrModeLabel: "QR Mode",
    .hotspotActiveFmt: "Hotspot active · %@",
    .hotspotWaitingInterface: "Waiting for Personal Hotspot interface…",
    .hotspotReachablePortFmt: "Files is reachable on port %d.",
    .hotspotStartingReceiver: "Starting Files receiver…",
    .hotspotTurnOnHint:
      "Turn on Settings ▸ Personal Hotspot. iOS brings the hotspot network up when the first device joins.",
    .hotspotFilesQrHint:
      "Scan in Files (“Scan QR to Join”) on a device that already joined this iPhone's Personal Hotspot.",
    .hotspotBrowserQrHint:
      "Scan with any camera or open in a browser after joining this iPhone's Personal Hotspot.",
    .hotspotJoinSsidFmt: "Join “%@”",
    .hotspotGuideStep1:
      "1. Turn on Settings ▸ Personal Hotspot (\"Maximize Compatibility\" if Android cannot see 5 GHz/6 GHz).",
    .hotspotGuideStep2Fmt:
      "2. Scan this QR with the Android or iPhone Camera app to join \"%@\" in one tap.",
    .hotspotGuideStep3: "3. Open Files on the other phone — it pairs automatically below.",
    .hotspotEditInfo: "Edit Hotspot Info",
    .hotspotSetupTitle: "Set Up Wi-Fi QR",
    .hotspotSetupHint:
      "iOS hides your Personal Hotspot password from apps. Save yours once (from Settings ▸ Personal Hotspot) to generate a Camera Wi-Fi QR every time.",
    .hotspotSsidLabel: "Hotspot Name (SSID)",
    .hotspotSsidMatchesHint: "Matches Settings ▸ General ▸ About ▸ Name.",
    .hotspotWifiPasswordLabel: "Wi-Fi Password",
    .hotspotPasswordPlaceholder: "8–63 characters",
    .a11yHidePassword: "Hide Password",
    .a11yShowPassword: "Show Password",
    .hotspotSaveShowQr: "Save & Show Wi-Fi QR",
    .hotspotCopyUrl: "Copy URL",
    .hotspotJoinedDevices: "Joined Devices",
    .hotspotJoinedEmptyIdle: "Devices that join this iPhone's Personal Hotspot appear here.",
    .hotspotJoinedEmptyWaiting:
      "Waiting for Files on a joined device… Open Files on the other phone.",
    .hotspotIphoneTipTitle: "iPhone ↔ iPhone Needs Zero Hotspot",
    .hotspotIphoneTipBody:
      "Keep Wi-Fi & Bluetooth on — nearby iPhones appear automatically via Apple peer-to-peer Wi-Fi (AWDL) even without a router.",
    .hotspotScanQrInstead: "Joining an Android Hotspot? Scan QR Instead",
    .qrDefaultTitle: "Scan QR to Join",
    .qrModeWifiHotspot: "Wi-Fi Hotspot",
    .qrModeDeviceAddress: "Device Address",
    .a11yTorchOff: "Turn off torch",
    .a11yTorchOn: "Turn on torch",
    .qrPreparingCamera: "Preparing camera…",
    .qrPointAtCode: "Point at a MiniFile or Wi-Fi Hotspot QR code",
    .qrCameraOffTitle: "Camera Access Turned Off",
    .qrCameraOffMsg:
      "Enable Camera access in Settings to scan QR codes, or pick a QR screenshot / enter details below.",
    .qrOpenSettings: "Open Settings",
    .qrCameraUnavailableTitle: "Camera Unavailable",
    .qrCameraUnavailableMsg:
      "Choose a QR image from Photos, paste a link from Clipboard, or enter hotspot / IP details manually below.",
    .qrPhotoBtn: "QR Photo",
    .qrClipboardNoText: "Clipboard does not contain text.",
    .qrHideManual: "Hide Manual",
    .qrEnterManually: "Enter Manually",
    .qrConnectionType: "Connection Type",
    .qrSsidPlaceholder: "Hotspot Wi-Fi Name (SSID)",
    .qrPasswordPlaceholder: "Password (leave blank if open)",
    .qrWpa3Toggle: "WPA3-Personal (SAE)",
    .qrContinueGuide: "Continue to Wi-Fi Join Guide",
    .qrAddressPlaceholder: "e.g. 172.20.10.1:8080 or http://192.168.43.1:8080",
    .qrConnectAddress: "Connect to Address",
    .qrCouldntLoadImage: "Could not load the selected image.",
    .qrNoCodeFound: "No QR code found in that image.",
    .qrUnrecognized: "Unrecognized QR code: expected MiniFile link, WIFI: QR, or http:// address.",

    // HTTP WebUI & /browse
    .webPcCompanion: "PC companion",
    .webLock: "Lock",
    .webUploadFiles: "Upload files",
    .webUploadFolder: "Upload folder",
    .webNewFolder: "New folder",
    .webDownloadZip: "Download ZIP",
    .webRefresh: "Refresh",
    .webSelectAll: "Select all",
    .webColName: "Name",
    .webColSize: "Size",
    .webColModified: "Modified",
    .webFolderEmpty: "This folder is empty",
    .webFolderEmptyDrop: "This folder is empty — drop files here to upload",
    .webDropPrompt: "Drop files or folders to upload",
    .webUploads: "Uploads",
    .webMinimize: "Minimize",
    .webEnterPin: "Enter PIN",
    .webEnterPinDesc: "Enter the PIN shown in the MiniFile app on your iPhone.",
    .webUnlock: "Unlock",
    .webErrEnterPin: "Please enter the PIN.",
    .webErrTooManyAttempts: "Too many attempts. Please wait a moment and try again.",
    .webErrIncorrectPin: "Incorrect PIN. Try again.",
    .webErrNetwork: "Network error — is the MiniFile app still open?",
    .webErrNetworkPhone: "Network error — is the MiniFile app still open on your iPhone?",
    .webErrRequestFailed: "Request failed (HTTP {status})",
    .webHome: "Home",
    .webDownloadAsZip: "Download as ZIP",
    .webDownload: "Download",
    .webActions: "Actions",
    .webErrNameEmpty: "Name cannot be empty.",
    .webErrNameInvalid: "Name contains invalid characters.",
    .webRenamedTo: "Renamed to “{name}”",
    .webDeleteTitle: "Delete {label}?",
    .webDeleteConfirmSingle:
      "This permanently removes the selected item from the iPhone. This cannot be undone.",
    .webDeleteConfirmMulti:
      "This permanently removes the selected items from the iPhone. This cannot be undone.",
    .webDeletedOne: "Deleted {n} item",
    .webDeletedMany: "Deleted {n} items",
    .webFolderCreated: "Folder created",
    .webItemsCount: "{n} items",
    .webErrReadOnly: "This device is read-only.",
    .webNetworkErrorShort: "Network error",
    .webUploadedOne: "Uploaded {n} file",
    .webUploadedMany: "Uploaded {n} files",
    .webFailedSuffix: ", {n} failed",
    .webUploadingProgress: "Uploading {cur} of {total} · {pct}% · {loaded} / {size}",
    .webUploadedSummary: "Uploaded {done} of {total}",
    .webWaiting: "Waiting",
    .webCanceled: "Canceled",
    .webFailedPrefix: "Failed: ",
    .webDropToPrefix: "to ",
    .webErrDropRead: "Could not read dropped items: ",
    .webBrowseDownloadFolder: "Download folder (.zip)",
    .webBrowseFullUi: "Full web UI",
    .webBrowseParentFolder: "Parent folder",
    .webBrowseDownloadLink: "download",
    .webErrAlreadyExists: "An item with that name already exists.",
    .webErrAccessDenied: "Access denied.",
    .webErrNotAFolder: "Target path is not a folder.",
    .webErrNoSpace: "Not enough free storage space.",
    .webErrNoFiles: "No files found to upload.",
    .webErrNotFound: "Item not found.",
    .webErrNotEmpty: "Folder is not empty.",
    .webErrTooLarge: "File or request is too large.",
    .netErrClosed: "Connection closed",
    .netErrTimeout: "Connection timed out",
    .netErrLineTooLong: "Protocol line too long",
    .netErrConnectFailedFmt: "Connect failed: %@",
    .netErrLocalNetworkDenied:
      "Local Network access is off for Files. Turn it on in Settings > Privacy & Security > Local Network, then try again.",
    .ftpErrTlsRequiredFmt:
      "The FTP server only accepts encrypted FTPS (FTP over TLS) connections, which Files does not support yet. Allow plain FTP on the server and try again. (%@)",
    .ftpErrSshPort:
      "This address is an SSH / SFTP server, not FTP. Use the server's FTP port (usually 21).",
    .a11yQrCode: "QR Code",
    .qrUnavailable: "QR unavailable",
    .hotspotAndroidFallback: "Android hotspot",

    // Photos / Gallery / Media Editors
    .galleryPhotos: "Photos",
    .gallerySeeAll: "See All",
    .galleryHomeSubtitleNotDetermined: "Browse, send and edit your photo library",
    .galleryHomeSubtitleLimitedFmt: "Limited access · %d items",
    .galleryHomeSubtitleCountFmt: "%d items",
    .galleryHomeSubtitleDenied: "Photo access is off · Tap to pick photos",
    .galleryEmptyTitle: "No photos or videos yet",
    .galleryEmptyMsg: "Photos and videos from your library will appear here.",
    .galleryFilterAll: "All",
    .galleryFilterPhotos: "Photos",
    .galleryFilterVideos: "Videos",
    .galleryGroupBy: "Group by",
    .galleryGroupDay: "Day",
    .galleryGroupMonth: "Month",
    .galleryGroupYear: "Year",
    .galleryGroupPlace: "Place",
    .galleryGroupAlbum: "Album",
    .galleryDensityTitle: "Grid size",
    .galleryDensityLarge: "Large",
    .galleryDensityMedium: "Medium",
    .galleryDensitySmall: "Small",
    .galleryVideoSortRecent: "Recent",
    .galleryVideoSortLargest: "Largest",
    .galleryVideoSortLongest: "Longest",
    .galleryToday: "Today",
    .galleryYesterday: "Yesterday",
    .galleryNoLocation: "No location",
    .galleryNearCoordsFmt: "Near %@",
    .gallerySeeAllCountFmt: "See all %d",
    .galleryRenamePlace: "Rename place",
    .galleryPlaceNamePlaceholder: "Place name",
    .galleryPermTitle: "Access Your Photos",
    .galleryPermBody:
      "Browse your photo library by date or place, send originals directly to nearby devices, or make quick edits.",
    .galleryPermContinue: "Continue",
    .galleryPermPickInstead: "Pick photos instead",
    .galleryPermDeniedTitle: "Photos Access Is Off",
    .galleryPermDeniedBody:
      "Enable Photos access in Settings to browse your library, or pick individual photos without granting full access.",
    .galleryPermOpenSettings: "Open Settings",
    .galleryPermPickPhotos: "Pick Photos…",
    .galleryLimitedBannerFmt: "Limited access · %d items",
    .galleryManage: "Manage",
    .gallerySelectMorePhotos: "Select more photos…",
    .galleryAllowFullAccess: "Allow full access",
    .galleryEdit: "Edit",
    .gallerySaveToPhotos: "Save to Photos",
    .galleryImportFromPhotos: "Import from Photos",
    .gallerySendSourceTitleFmt: "Send to %@",
    .gallerySendSourceFiles: "Files",
    .gallerySendSourceFilesSub: "Pick documents or folders from Files",
    .gallerySendSourcePhotos: "Photos",
    .gallerySendSourcePhotosSub: "Pick photos or videos without full access",
    .galleryExportOptionsTitle: "Export Options",
    .galleryFormatOriginal: "Original",
    .galleryFormatCompatible: "Most compatible",
    .galleryFormatOriginalSub: "Keep original HEIC / MOV quality",
    .galleryFormatCompatibleSub: "Convert to JPEG / H.264 MP4",
    .galleryLocationKept: "Location kept",
    .galleryLocationRemoved: "Location removed",
    .galleryRemoveLocation: "Remove location",
    .galleryIncludeLiveVideo: "Include Live Photo video",
    .galleryPreparingItemsFmt: "Preparing %d items",
    .galleryDownloadingCloudFmt: "Downloading from iCloud %d / %d",
    .galleryKeepFilesOpen: "Keep Files open while preparing",
    .gallerySavedToPhotosFmt: "Saved %d item(s) to Photos",
    .galleryOnlyMediaCanSave: "Only photos and videos can be saved to Photos",
    .galleryNotEnoughSpaceFmt: "Not enough storage space (need %@, %@ free)",
    .galleryDestPhotosSub: "Save photos & videos to system Photos",
    .galleryItemUnavailable: "This item is no longer available",
    .galleryCloudOffline: "Couldn't download from iCloud. Check your connection.",
    .galleryDetailsResolution: "RESOLUTION",
    .galleryDetailsDuration: "DURATION",
    .galleryDetailsLocation: "LOCATION",
    .galleryDetailsCaptured: "CAPTURED",
    .galleryEditSaveCopy: "Save copy",
    .galleryEditSaveOverwrite: "Save",
    .galleryEditSaveOverwriteSub: "Reversible in iOS Photos",
    .galleryEditLivePhotoNotice:
      "Saving edits to a Live Photo keeps the still image and turns off Live playback.",
    .galleryEditRotate: "Rotate",
    .galleryEditFlip: "Flip",
    .galleryEditCrop: "Crop",
    .galleryEditTrim: "Trim",
    .galleryEditCut: "Cut",
    .galleryEditClearCut: "Clear cut",
    .galleryEditMute: "Mute",
    .galleryEditUnmute: "Sound on",
    .galleryEditAspectFree: "Free",
    .galleryEditAspectOriginal: "Original",
    .galleryEditActualCutFmt: "Actual cut: %@ – %@ (keyframes aligned)",
    .galleryEditKeyframesAligned: "Keyframes aligned · Lossless",
    .galleryEditCropReencodeNote: "Spatial crop re-encodes video",
    .galleryEditClipTooShort: "Clip too short for lossless trim",
    .galleryEditVideoUnsupported: "This video format can't be edited",
    .galleryEditDiscardTitle: "Discard edits?",
    .galleryEditDiscardMsg: "Your unsaved changes will be lost.",
    .galleryEditSavedCopy: "Saved edited copy",
    .galleryEditSaved: "Edits saved",
    .galleryEditFailedFmt: "Couldn't save edit: %@",
    .settingsPhotosHeader: "Photos",
    .settingsPhotosShowOnHome: "Show Photos on Home",
    .settingsPhotosDefaultGroup: "Default grouping",
    .settingsPhotosExportFormat: "Export format",
    .settingsPhotosRemoveLocation: "Remove location on export",
    .settingsPhotosIncludeLiveVideo: "Include Live Photo video",
    .settingsPhotosOnlinePlaces: "Use online place names",
    .settingsPhotosOnlinePlacesSub:
      "Sends rounded location (~1 km) to Apple to resolve district names",
    .settingsPhotosOfflineHint:
      "Place grouping uses an offline city catalog by default. Online lookup stays off unless enabled above.",
    .galleryErrNoItemsSelected: "No items selected",
    .galleryErrDecodeFailed: "Couldn't decode image",
    .galleryErrEncodeFailed: "Couldn't write edited image",
    .galleryErrVideoExportUnavailable: "Video export is unavailable on this device",
    .galleryErrVideoExportFailed: "Video export did not complete",
    .galleryErrNoEditsToApply: "No edits to apply",
    .galleryEditKeyframesUnavailable: "Could not locate video keyframes for lossless cut",

    // iCloud Server
    .serverICloudTitle: "iCloud",
    .serverICloudSubtitle: "Drive & Photos",
    .modalAddServerICloudSub: "iCloud Drive & iCloud Photos",
    .icloudSignInTitle: "Sign in to iCloud",
    .icloudReauthTitle: "Sign in to iCloud Again",
    .icloudAccountNamePlaceholder: "Account label (optional)",
    .icloudAppleId: "Apple ID",
    .icloudPassword: "Password",
    .icloudPasswordNotSaved: "Your password is never stored on this device.",
    .icloudRegion: "Region",
    .icloudRegionAuto: "Auto",
    .icloudRegionGlobal: "Global",
    .icloudRegionChina: "China Mainland",
    .icloudSigningIn: "Signing in to iCloud…",
    .icloudContinue: "Continue",
    .icloud2faTitle: "Two-Factor Authentication",
    .icloud2faPushHint: "Enter the 6-digit verification code shown on your trusted Apple device.",
    .icloud2faChinaSwitchHint:
      "Your account uses China Mainland iCloud. Enter the new verification code to finish signing in.",
    .icloud2faSmsHintFmt: "Enter the 6-digit code sent to %@.",
    .icloud2faCode: "Verification Code",
    .icloudVerify: "Verify",
    .icloudResendPush: "Resend to Apple Devices",
    .icloudUseSms: "Send SMS Instead",
    .icloudSelectPhone: "Choose a trusted phone number",
    .icloudAdpTitle: "Approve on Apple Device",
    .icloudAdpDesc:
      "Advanced Data Protection is enabled. Approve web access on your trusted Apple device, and make sure \"Access iCloud Data on the Web\" is turned on.",
    .icloudApprovePcsAction: "Approve Access",
    .icloudWebAccessDisabled:
      "Web access is disabled. Turn on \"Access iCloud Data on the Web\" in iCloud Settings on your Apple device.",
    .icloudFido2Unsupported: "Accounts using hardware security keys are not supported yet.",
    .icloudInvalidCredentials: "Incorrect Apple ID or password.",
    .icloudInvalid2faCode: "Incorrect verification code. Try again.",
    .icloudSessionExpired: "iCloud session expired — sign in again",
    .icloudPhotosReadOnly: "iCloud Photos is read-only",
    .icloudRootReadOnly: "Open iCloud Drive to create or upload files",
    .icloudEmptyFileUnsupported: "iCloud Drive does not support empty files.",
    .icloudUntrustedHost: "Blocked connection to an untrusted host.",
    .icloudSharedAlbumsLoadFailed: "Couldn't load Shared Albums",
    .icloudSharedAlbumsLoadFailedMsg: "Tap Retry to try loading Shared Albums again.",
    .toastAddedICloudFmt: "Added %@",
    .toastSignedInICloudFmt: "Signed in to %@",
    .modalRemoveICloudTitle: "Remove iCloud Account?",
    .modalRemoveICloudMessage:
      "Removes this iCloud server bookmark and clears its saved session from this device. Your files in iCloud are not affected.",
    .deleteBodyICloud: "Items in iCloud Drive will be moved to Recently Deleted.",
    .icloudReauthAction: "Re-authenticate",
    .icloudServiceUnavailable: "iCloud service is temporarily unavailable. Try again later.",
    .icloudRequestFailedFmt: "iCloud request failed (HTTP %d). Try again.",
    .icloudUnexpectedResponse: "Received an unexpected response from iCloud. Try again.",
    .icloudUploadDiskSpaceFmt: "Not enough free storage on this device to prepare the upload (%@).",
    .icloudPcsApprovedFmt: "Approved iCloud access for %@",
  ]

  // MARK: - Simplified Chinese (zh)

  private static let zhTable: [L10nKey: String] = [
    // Common
    .ok: "好",
    .cancel: "取消",
    .close: "关闭",
    .done: "完成",
    .save: "保存",
    .delete: "删除",
    .remove: "移除",
    .rename: "重命名",
    .copy: "复制",
    .cut: "剪切",
    .paste: "粘贴",
    .create: "创建",
    .add: "添加",
    .connect: "连接",
    .disconnect: "断开连接",
    .retry: "重试",
    .clear: "清除",
    .export: "导出",
    .share: "分享",
    .open: "打开",
    .send: "发送",
    .sendEllipsis: "发送…",
    .accept: "接受",
    .decline: "拒绝",
    .select: "选择",
    .all: "全选",
    .none: "全不选",
    .more: "更多",
    .info: "信息",
    .reset: "重置",
    .go: "跳转",
    .folder: "文件夹",
    .file: "文件",
    .unknown: "未知",
    .on: "开",
    .off: "关",
    .toggle: "开关",
    .live: "在线",
    .running: "运行中",
    .workingEllipsis: "处理中…",
    .loadingEllipsis: "正在加载…",
    .searchingEllipsis: "正在搜索…",
    .calculatingEllipsis: "正在计算…",
    .preparingEllipsis: "正在准备…",
    .connectingEllipsis: "正在连接…",
    .scanningEllipsis: "正在扫描…",
    .testingEllipsis: "正在测试…",
    .verifyingEllipsis: "正在验证…",
    .signingInEllipsis: "正在登录…",
    .cancelled: "已取消",
    .readOnly: "只读",
    .readOnlyLower: "只读",
    .root: "根目录",
    .onMyIphone: "我的 iPhone",
    .receivedLabel: "已接收",

    // Language Selector
    .settingsLanguageHeader: "语言",
    .langSystemDefault: "跟随系统",
    .settingsLanguageHint: "立即生效于应用界面及内置 HTTP 网页端，无需重启。",

    // Main Tabs
    .tabBrowse: "浏览",
    .tabTransfer: "传输",
    .tabSettings: "设置",

    // Core
    .opMoving: "正在移动",
    .opCopying: "正在复制",
    .opDeleting: "正在删除",
    .opCompressing: "正在压缩",
    .opExtracting: "正在解压",
    .opImporting: "正在导入",
    .opPreparing: "正在准备",
    .opSaving: "正在保存",
    .opExportingFmt: "正在导出 %@",
    .opMovedVerb: "已移动",
    .opCopiedVerb: "已复制",
    .opDeletedVerb: "已删除",
    .errCannotMoveIntoSelfFmt: "无法将“%@”移动到其自身内部",
    .errCannotCopyIntoSelfFmt: "无法将“%@”复制到其自身内部",
    .errFileNameEmpty: "文件名不能为空",
    .errInvalidFileName: "文件名无效",
    .errInvalidFolderName: "文件夹名无效",
    .errFileNameSlashes: "文件名不能包含斜杠",
    .errFileNameInvalidChars: "文件名包含无效字符",
    .errFileNameTooLongFmt: "文件名过长（最多 %d 字节）",
    .incomingSummaryItemOne: "1 个项目",
    .incomingSummaryItemsFmt: "%d 个项目",
    .incomingSummaryFolderOne: "1 个文件夹",
    .incomingSummaryFoldersFmt: "%d 个文件夹",
    .incomingQuickCurrentFmt: "当前：%@",
    .incomingSavedSingleFmt: "已将 %@ 保存到 %@",
    .incomingSavedSingleFailedFmt: "已将 %@ 保存到 %@（%d 项失败）",
    .incomingSavedMultiFmt: "已将 %d 个项目保存到 %@",
    .incomingSavedMultiFailedFmt: "已将 %d 个项目保存到 %@（%d 项失败）",
    .incomingSaveFailedFmt: "保存失败：%@",
    .incomingNothingSaved: "未保存任何内容",
    .vfsNotFoundFmt: "未找到：%@",
    .vfsAlreadyExistsFmt: "已存在：%@",
    .vfsNotADirectoryFmt: "不是文件夹：%@",
    .vfsIsADirectoryFmt: "目标为文件夹：%@",
    .vfsNotEmptyFmt: "文件夹非空：%@",
    .vfsInvalidNameFmt: "名称无效：%@",
    .vfsAccessDeniedFmt: "访问被拒绝：%@",
    .vfsPathTraversalFmt: "路径超出共享根目录：%@",
    .vfsReadOnly: "此位置为只读",
    .vfsUnsupportedFmt: "不支持的操作：%@",
    .hotspotPassEmpty: "请输入“设置 ▸ 个人热点”中的 Wi-Fi 密码。",
    .hotspotPassTooShort: "Wi-Fi 密码至少需要 8 个字符。",
    .hotspotPassTooLong: "Wi-Fi 密码最多为 63 个字符。",
    .hotspotPassInvalidChars: "请仅使用标准 ASCII 字母、数字和符号（不含表情或重音字符）。",

    // AppModel
    .toastCouldntOpenFmt: "无法打开 %@",
    .toastUnavailableFmt: "%@ 不可用：%@",
    .toastMountedFmt: "已挂载 %@",
    .toastCouldNotMountFmt: "无法挂载文件夹：%@",
    .toastRemovedFromFavorites: "已从收藏夹移除",
    .toastAddedToFavorites: "已添加到收藏夹",
    .toastAnotherOpRunning: "另有操作正在进行中",
    .toastAlreadyExistsFmt: "已存在：%@",
    .toastCreatedFmt: "已创建 %@",
    .toastExtractedToFolderFmt: "已解压 %d 个项目到 %@",
    .toastExtractedFmt: "已解压 %d 个项目",
    .opSummaryBaseOneFmt: "%@ %d 个项目",
    .opSummaryBaseManyFmt: "%@ %d 个项目",
    .opSummarySkippedFmt: "，跳过 %d 个",
    .opSummaryFailedFmt: "，%d 个失败：%@",

    // LuminousDesignSystem
    .storageUsedCaps: "已用",
    .deleteBodyDrive: "项目将被移至 Google Drive 回收站。",
    .deleteBodyPermanent: "此操作无法撤销。",
    .deleteFolderTitle: "删除文件夹？",
    .deleteFileTitle: "删除文件？",
    .deleteItemsTitleFmt: "删除 %d 个项目？",
    .deleteItemsConfirmFmt: "删除 %d 个项目",
    .deleteMoreFmt: " 等其余 %d 项",
    .deleteSelectedItemsFmt: "已选 %d 个项目",
    .deleteItemsCountSizeFmt: "%d 个项目 · %@",
    .deleteItemsSelectedFmt: "已选 %d 个项目",

    // RootView / HomeView / FavoritesView
    .statusServerLive: "服务已开启",
    .statusBleReady: "BLE 就绪",
    .statusHidden: "已隐藏",
    .a11yTransferStatus: "传输状态",
    .storageUsageSummaryFmt: "已用 %@ / 共 %@ · 可用 %@",
    .storageTapToBrowse: "点击浏览本地存储",
    .legendUsed: "已用",
    .legendLocal: "本地",
    .legendReceived: "已接收",
    .quickNewFolder: "新建文件夹",
    .quickImport: "导入",
    .quickAddServer: "添加服务器",
    .quickUsbMount: "USB / 挂载",
    .sectionFavorites: "收藏夹",
    .favoritesManage: "管理",
    .favoritesEmptyTitle: "暂无收藏",
    .favoritesEmptySubtitle: "在浏览页面收藏任意文件夹即可快速访问。",
    .favoritesRestoreDefaults: "恢复默认",
    .favoritesReceivedSubtitle: "/Received · 接收的文件",
    .sectionServers: "服务器",
    .serversConnectedCountFmt: "已连接 %d 个",
    .serverDriveSubtitle: "连接账号",
    .serverCloudBadge: "云端",
    .serverFtpTitle: "FTP 服务器",
    .serverFtpSubtitle: "添加主机或 NAS",
    .actionRemoveAccount: "移除账号",
    .actionEditServer: "编辑服务器",
    .actionDeleteServer: "删除服务器",
    .actionUnmount: "卸载",
    .sectionExternal: "外部存储",
    .externalMountedSubtitle: "已挂载文件夹 · USB / SMB / iCloud",
    .externalAddFolderOrUsb: "添加文件夹或 USB 设备…",
    .externalFooterHint: "来自文件、iCloud 云盘、SMB 共享和 USB OTG 设备的文件夹将在重启后保持挂载。",
    .modalNewFolderTitle: "新建文件夹",
    .modalNewFolderInFmt: "在 %@ 中创建文件夹。",
    .modalFolderNamePlaceholder: "文件夹名称",
    .modalNewFolderDefault: "新建文件夹",
    .modalAddServerTitle: "添加服务器",
    .modalAddServerMessage: "将远程存储直接连接到 Files。",
    .modalAddServerFtpSub: "连接本地 NAS 或远程 FTP 主机",
    .modalAddServerDriveSub: "使用 OAuth 登录或粘贴令牌",
    .modalRenameFavoriteTitle: "重命名收藏",
    .modalNamePlaceholder: "名称",
    .modalRemoveFavoriteTitle: "移除收藏？",
    .modalRemoveFavoriteMessage: "仅移除快捷方式，不会影响原始文件。",
    .modalUnmountTitle: "卸载外部文件夹？",
    .modalUnmountMessage: "原设备或共享中的文件将保持完好。",
    .modalUnmountSubtitle: "外部挂载位置",
    .toastUnmountedFmt: "已卸载 %@",
    .modalDeleteFtpTitle: "删除 FTP 服务器？",
    .modalDeleteFtpMessage: "该服务器已保存的登录凭据将从此设备移除。",
    .toastRemovedFmt: "已移除 %@",
    .modalRemoveDriveTitle: "移除 Google Drive？",
    .modalRemoveDriveMessage: "仅从 Files 断开账号连接，不影响云端文件。",
    .toastImportedToReceivedFmt: "已导入 %d 个项目到 Received",
    .actionMoveUp: "上移",
    .actionMoveDown: "下移",
    .actionRemoveFromFavorites: "移出收藏夹",
    .actionAddToFavorites: "添加到收藏夹",
    .favoritesEmptySheetTitle: "暂无收藏",
    .favoritesEmptySheetSubtitle: "在浏览页面收藏任意文件夹或文件即可一键访问。",
    .clipboardItemsMoveFmt: "待移动 %d 个项目",
    .clipboardItemsCopyFmt: "待复制 %d 个项目",
    .clipboardPasteHere: "粘贴到此处",
    .clipboardPasteToReceived: "粘贴到 Received",

    // BrowserView / PropertiesSheet / DestinationPicker
    .sortName: "名称",
    .sortSize: "大小",
    .sortDate: "日期",
    .sortType: "类型",
    .sortSummaryFmt: "排序：%@ %@",
    .sortByTitle: "排序方式",
    .sortAscending: "升序",
    .sortFoldersFirst: "文件夹优先",
    .sortShowHidden: "显示隐藏文件",
    .searchInFolderPlaceholder: "在当前文件夹中搜索",
    .a11ySearchFolder: "搜索文件夹",
    .selectedCountFmt: "已选 %d 项",
    .actionInvert: "反选",
    .actionCopyToEllipsis: "复制到…",
    .actionMoveToEllipsis: "移动到…",
    .actionShareEllipsis: "分享…",
    .toastCutItemsFmt: "已剪切 %d 个项目 — 打开目标文件夹后粘贴",
    .toastCopiedItemsFmt: "已复制 %d 个项目 — 打开目标文件夹后粘贴",
    .toastCopiedNameFmt: "已复制 %@",
    .toastCutNameFmt: "已剪切 %@",
    .toastRenamedToFmt: "已重命名为 %@",
    .toastImportedFmt: "已导入 %d 个项目",
    .browserResultsCountFmt: "%d 个结果",
    .browserItemOne: "1 个项目",
    .browserItemsCountFmt: "%d 个项目",
    .emptyLocationUnavailable: "位置不可用",
    .emptyLocationUnavailableMsg: "请重新连接设备或检查服务器设置。",
    .emptyCouldntLoadFolder: "无法加载文件夹",
    .emptyNoResults: "无匹配结果",
    .emptyNoResultsMsg: "请尝试其他文件名或清除筛选条件。",
    .emptyFolderTitle: "空文件夹",
    .emptyFolderMsg: "新建文件夹或文件以开始使用。",
    .actionNewFile: "新建文件",
    .actionImportFiles: "导入文件",
    .a11yListView: "列表视图",
    .a11yGridView: "网格视图",
    .dockMove: "移动",
    .dockArchive: "压缩",
    .dockCopyTo: "复制到",
    .actionCompressZip: "压缩为 ZIP",
    .actionExtractHere: "解压到当前位置",
    .actionExportAs: "导出为",
    .actionSendToDeviceEllipsis: "发送到设备…",
    .actionProperties: "属性",
    .modalNewFileTitle: "新建文件",
    .modalFileNamePlaceholder: "文件名",
    .modalOpenInTextEditor: "在文本编辑器中打开",
    .modalCompressMessageFmt: "将在 %2$@ 中压缩 %1$d 个项目。",
    .modalArchiveNamePlaceholder: "压缩包名称",
    .modalCreateZip: "创建 ZIP",
    .propertiesCopyPath: "复制路径",
    .toastPathCopied: "路径已复制",
    .propertiesLocationCaps: "位置",
    .propertiesSizeTypeCaps: "大小 · 类型",
    .propertiesModifiedCaps: "修改时间",
    .propertiesKindCaps: "种类",
    .propertiesRemoteIdCaps: "远程 ID",
    .propertiesChecksumsCaps: "校验和",
    .checksumVerified: "校验通过",
    .checksumMismatch: "不匹配",
    .checksumVerifyPlaceholder: "验证预期哈希值（MD5 或 SHA-256）",
    .checksumCalculateBtn: "计算 MD5 和 SHA-256",
    .toastHashCopiedFmt: "已复制 %@",
    .a11yCopyHashFmt: "复制 %@",
    .destLocations: "位置",
    .destMoveTo: "移动到",
    .destCopyTo: "复制到",
    .destNoSubfolders: "此处没有子文件夹",
    .destMoveHere: "移动到此处",
    .destCopyHere: "复制到此处",

    // SaveToFilesSheet
    .saveToFilesTitle: "保存到 Files",
    .savingToFmt: "正在保存到 %@…",
    .saveRetryBtn: "重试保存",
    .saveItemHeader: "待保存项目",
    .saveItemsHeader: "待保存项目",
    .saveItemsReadyFmt: "%d 个项目待保存",
    .a11yRemoveItemFmt: "移除 %@",
    .saveDestinationHeader: "保存位置",
    .saveBrowseLocationsHeader: "浏览本机与外部存储",
    .saveBrowseLocalSub: "浏览文件夹或新建文件夹",
    .saveExternalSub: "外部文件夹 / USB",
    .saveRemoteHint: "在“浏览 ▸ 服务器”中配置 FTP 服务器或 Google Drive 账号，即可直接保存到远程存储。",
    .saveFtpServersHeader: "FTP 服务器",
    .toastCancelledWithCountFmt: "已取消（已保存 %d 项）",
    .saveErrorUnavailableFmt: "%@ 不可用。",
    .saveErrorFailed: "保存文件失败。",
    .saveUseFolder: "选择此文件夹",
    .saveHere: "保存到此处",
    .saveCreateFolderInFmt: "在 %@ 中新建文件夹。",
    .saveLocationUnavailableMsg: "请重新连接或重新配置此位置以保存文件。",
    .saveConnectingToFmt: "正在连接到 %@…",
    .saveLoadingFolders: "正在加载文件夹…",
    .saveCouldntLoadFolders: "无法加载文件夹",
    .saveNoSubfoldersMsg: "点击“保存到此处”直接保存，或新建子文件夹。",

    // Viewers
    .viewerCantOpenFile: "无法打开文件",
    .viewerOpeningFmt: "正在打开 %@…",
    .a11yQuickLook: "快速查看",
    .viewerUnsavedTitle: "未保存的更改",
    .viewerDiscardMessageFmt: "是否放弃对 %@ 的修改？",
    .viewerDiscardBtn: "放弃更改",
    .viewerKeepEditingBtn: "继续编辑",
    .pdfInvalid: "无效的 PDF 文件",
    .pdfSearchPlaceholder: "在文档中搜索",
    .pdfModeScroll: "连续滚动",
    .pdfModePages: "单页翻页",
    .pdfGoToPageTitle: "跳转到页面",
    .pdfGoToPageMsgFmt: "请输入 1 到 %d 之间的页码。",
    .pdfPagePlaceholder: "页码",
    .imageUnsupported: "不支持的图片格式",
    .editorTooLargeReadOnly: "仅显示前 2 MB（只读模式）。",
    .editorReadOnlyFile: "只读文件。",
    .editorEditAnyway: "仍然编辑",
    .editorSaveAsTitle: "另存为",
    .editorSaveAsEllipsis: "另存为…",
    .editorPrettyJson: "格式化 JSON",
    .editorFind: "查找",
    .editorWrap: "自动换行",
    .editorMenuView: "视图",
    .editorIncreaseFontFmt: "增大字号（%d pt）",
    .editorDecreaseFontFmt: "减小字号（%d pt）",
    .editorLineNumbers: "显示行号",
    .editorWordWrap: "自动换行",
    .editorMonospacedFont: "等宽字体",
    .editorEncoding: "编码",
    .editorLineEndings: "换行符",
    .editorReplaceWith: "替换为",
    .editorReplace: "替换",
    .editorStatusBarFmt: "第 %d 行，第 %d 列 · 共 %d 行 · %@ · %@",
    .editorModified: "已修改",
    .toastInvalidJson: "无效的 JSON",
    .toastSaved: "已保存",
    .toastSaveFailedFmt: "保存失败：%@",
    .toastSavedAsFmt: "已另存为 %@",
    .toastSaveAsFailedFmt: "另存为失败：%@",
    .archiveSummaryFmt: "%d 个项目 · 共 %@",
    .archiveUnsafeWarning: "检测到不安全路径（已自动拦截 Zip-Slip 风险条目）",
    .archiveExtractHereShort: "此处",
    .archiveExtractSelectedFmt: "解压所选（%d）",
    .archiveExtractToFolder: "解压到文件夹",

    // Settings / Feedback / FTP / Drive
    .settingsDeviceHeader: "设备",
    .settingsDeviceName: "设备名称",
    .settingsDeviceNamePlaceholder: "设备名称",
    .settingsDeviceId: "设备 ID",
    .settingsDiagnosticsHeader: "诊断",
    .settingsDiagLogging: "诊断日志",
    .settingsDiagRecordingFmt: "记录中 · %@",
    .settingsDiagOffSavedFmt: "已关闭 · 已保存 %@",
    .toastDiagCopied: "诊断日志已复制",
    .toastExportFailedFmt: "导出失败：%@",
    .settingsDiagFooter: "记录本地传输、蓝牙和热点事件（上限 1 MB）用于排查问题。密码与令牌会自动脱敏。",
    .modalClearDiagTitle: "清除诊断日志？",
    .modalClearDiagMessage: "这将删除本地记录的所有传输与网络诊断数据。",
    .modalClearDiagTarget: "诊断日志包",
    .modalClearDiagConfirm: "清除日志",
    .toastDiagCleared: "诊断日志已清除",
    .settingsAgentFeedbackHeader: "反馈给 Agent",
    .settingsSendFeedback: "发送反馈给 Agent",
    .settingsConfigureFeedbackEmail: "点击配置邮箱并发送反馈",
    .settingsAboutHeader: "关于",
    .settingsAppRow: "应用",
    .settingsAppValue: "Files（MiniFile iOS 版）",
    .settingsVersionRow: "版本",
    .settingsProjectGitHub: "GitHub 项目主页",
    .feedbackRecipientHeader: "收件人邮箱",
    .feedbackInvalidEmail: "请输入有效的邮箱地址",
    .feedbackSubjectPrefixHintFmt: "主题将自动附加 %@: [%@] 前缀。",
    .feedbackContentHeader: "反馈内容",
    .feedbackTitleOptional: "标题（可选）",
    .feedbackDescPlaceholder: "问题描述（复现步骤、期望行为或改进建议）",
    .feedbackAttachmentsHeader: "附件（可选）",
    .feedbackPickImages: "选择图片附件",
    .feedbackIncludeRecentLogs: "附带最近约 10 分钟诊断日志",
    .feedbackIncludeRecentLogsFooter: "日志仅暂存于内存，日常不写入磁盘；发送时会自动脱敏密码与令牌。",
    .feedbackGmailShareHint: "已复制接收邮箱，请在分享面板中选择 Gmail，粘贴收件人并确认主题。",
    .feedbackGmailPreShareNote: "未配置系统邮箱时将通过分享面板发送，点击发送后会自动复制接收邮箱，请在 Gmail 中粘贴收件人。",
    .feedbackSendBtn: "发送反馈邮件",
    .feedbackNavTitle: "反馈给 Agent",
    .feedbackSentBanner: "反馈已发送。",
    .feedbackSavedDraftBanner: "反馈已保存为草稿。",
    .feedbackSendFailedBanner: "邮件发送失败，请重试。",
    .feedbackNoMailAppBanner: "未能打开邮件应用，请安装 Gmail 或配置系统邮箱。",
    .toastFeedbackEmailCleared: "已清除反馈邮箱",
    .toastFeedbackEmailSaved: "已保存反馈邮箱",
    .toastFeedbackConfigureEmailFirst: "请先配置有效的反馈邮箱",
    .toastFeedbackCopied: "已复制反馈内容到剪贴板",
    .toastFeedbackNoMailClient: "未检测到邮件客户端，反馈内容已复制到剪贴板",
    .ftpServerHeader: "服务器",
    .ftpNameOptional: "名称（可选）",
    .ftpHostOrIp: "主机或 IP",
    .ftpPort: "端口",
    .ftpRemoteFolderOptional: "远程文件夹（可选）",
    .ftpLoginHeader: "登录",
    .ftpAnonymous: "匿名登录",
    .ftpUsername: "用户名",
    .ftpPassword: "密码",
    .ftpUtf8Names: "UTF-8 文件名",
    .ftpTestConnection: "测试连接",
    .ftpAddServerTitle: "添加 FTP 服务器",
    .ftpTestConnectedFmt: "已连接 · %2$@ 中共 %1$d 个项目",
    .ftpTestFailedFmt: "连接失败：%@",
    .driveConnectedAccounts: "已连接账号",
    .toastDisconnectedFmt: "已断开 %@",
    .driveSignInGoogle: "使用 Google 登录",
    .driveOAuthHint: "直接通过 Google OAuth 2.0 (PKCE) 登录，无需额外配置客户端 ID。",
    .driveAdvancedOptions: "高级选项",
    .driveCustomIdBadge: "自定义 ID",
    .driveAccountLabel: "账号标签",
    .driveCustomClientId: "自定义 iOS OAuth 客户端 ID（可选）",
    .driveClientSecret: "客户端密钥（可选）",
    .driveRedirectFmt: "回调地址：%@",
    .driveUsePastedToken: "改用粘贴令牌 / rclone 配置",
    .drivePasteTokenTitle: "粘贴令牌 / rclone 配置",
    .driveBackToGoogleSignIn: "返回 Google 登录",
    .driveAddAccount: "添加账号",
    .drivePasteHint:
      "粘贴访问令牌、`rclone authorize drive` / `minifile gdrive-auth` 输出的 JSON，或 rclone.conf 的 [drive] 配置段。",
    .toastAddedFmt: "已添加 %@",
    .driveVerifyFailedFmt: "验证失败：%@",
    .driveTokenNotFound: "在粘贴的文本中未找到访问令牌。",
    .driveSignInCancelled: "登录已取消",
    .driveExportPlainText: "纯文本",

    // Services / TransferView / PeerTransfer
    .peerEndpointBluetooth: "蓝牙",
    .peerEndpointNearby: "附近",
    .peerBadgeBluetooth: "蓝牙",
    .peerBadgeNearbyP2p: "附近直连（无需 Wi-Fi）",
    .peerBadgeHotspot: "热点",
    .transferBadgeNearbyP2p: "附近直连",
    .transferSendingToFmt: "正在发送给 %@",
    .transferReceivingFromFmt: "正在接收来自 %@",
    .transferProgressFilesFmt: "%d/%d 个文件 · %@ / %@",
    .transferProgressShortFmt: "%d/%d · %@ / %@",
    .transferNearbyDevices: "附近设备",
    .transferDiscoverableSub: "可通过 BLE、LAN 和 AWDL 发现",
    .transferHiddenSub: "已对附近设备隐藏",
    .transferDiscoverableLabel: "允许发现",
    .transferLookingForPeers: "正在通过蓝牙、Wi-Fi 和附近直连搜索设备… 请在对方手机上打开 Files，无需扫码或密码。",
    .actionForget: "忘记",
    .transferAddByIp: "通过 IP 添加",
    .transferScanNetwork: "扫描网络",
    .transferServerTitle: "HTTP 与 FTP 服务器",
    .transferServerIdleSub: "通过浏览器或 FTP 客户端共享文件",
    .transferServerA11y: "HTTP 与 FTP 服务器",
    .transferShareRootFmt: "共享根目录：%@",
    .transferAwdlHint: "附近的 iPhone 仍可通过点对点 Wi-Fi（AWDL）直接连接。",
    .transferConfigAnon: "匿名",
    .transferConfigAuth: "需认证",
    .transferHttpPort: "HTTP 端口",
    .transferHttpPinOptional: "HTTP PIN 码（可选）",
    .transferFtpPort: "FTP 端口",
    .transferFtpAnonLogin: "允许 FTP 匿名登录",
    .transferFtpUsername: "FTP 用户名",
    .transferFtpPassword: "FTP 密码",
    .transferShareRootLocal: "我的 iPhone (/)",
    .transferShareRootReceived: "已接收 (/Received)",
    .conflictRename: "重命名",
    .conflictOverwrite: "覆盖",
    .conflictSkip: "跳过",
    .approvalOn: "需确认",
    .approvalAutoAccept: "自动接收",
    .transferSettingsTitle: "传输设置",
    .transferWhenFileExists: "文件已存在时",
    .transferRequireApproval: "接收前确认",
    .transferShareRootTitle: "共享根目录",
    .transferActivityLogFmt: "活动日志（%d）",
    .transferClearLog: "清空日志",
    .transferNoEvents: "暂无传输记录。",
    .modalAddPeerTitle: "通过 IP 添加设备",
    .modalAddPeerMsg: "输入 IP:端口（例如 192.168.1.20:8080）或 minifile:// 链接。",
    .modalForgetPeerTitle: "忘记设备？",
    .modalForgetPeerMsg: "将此设备从附近设备列表中移除，直到下次发现。",
    .incomingOfferTitleFmt: "%@ 想向你发送文件",
    .incomingOfferDetailsFmt: "%d 个文件 · %@\n来自 %@",
    .sendSheetTitle: "发送到设备",
    .sendSheetSectionFmt: "发送 %d 个项目到",
    .sendSheetLooking: "正在通过 Wi-Fi、附近直连和蓝牙搜索附近手机… 请在对方设备上保持打开 MiniFile。",
    .sendSheetManualHeader: "手动连接",
    .sendSheetScanThisNetwork: "扫描当前网络",
    .toastNoFilesHostOnWifi: "当前 Wi-Fi 未发现 Files 主机 — 请先加入 Android 热点（可用相机扫描其二维码）",
    .toastConnectedReadyFmt: "已连接到 %@ — 可立即收发文件",
    .toastConnectedFmt: "已连接到 %@",
    .toastCouldntReadFilesFmt: "无法读取所选文件：%@",
    .toastReceivedIntoFmt: "已接收 %d 个文件到 Received/",
    .toastIncomingCancelled: "已取消接收传输",
    .toastIncomingEndedFmt: "接收传输已中断：%@",
    .toastIncomingEnded: "接收传输已结束",
    .toastSendCancelled: "已取消发送",
    .toastSentFilesFmt: "已发送 %d 个文件给 %@",
    .toastSentPartialFmt: "已发送 %d 个，%d 个失败：%@",
    .toastSentBluetoothFmt: "已通过蓝牙发送 %d 个文件给 %@",
    .toastHttpServerFailedFmt: "HTTP 服务器启动失败：%@",
    .toastFtpServerFailedFmt: "FTP 服务器启动失败：%@",
    .toastCouldntReachFmt: "无法连接到 %@：%@",
    .toastNoDevicesFound: "当前网络未发现设备",
    .toastFoundDevicesFmt: "发现 %d 台设备",
    .toastCouldntConnectFmt: "无法连接到 %@：%@",
    .toastCopiedUrlFmt: "已复制 %@",
    .statusPreparingFiles: "正在准备文件…",
    .statusWaitingAcceptFmt: "等待 %@ 接受…",
    .statusConnectingToFmt: "正在连接 %@…",
    .statusSendingBluetooth: "正在通过蓝牙发送…",

    // Activity Log
    .logHotspotReadyFmt: "%@ 的热点已就绪：%@",
    .logDiscoverable: "已允许附近设备发现",
    .logHidden: "已对附近设备隐藏",
    .logFoundOnGatewayFmt: "在热点网关发现 %@（%@:%d）",
    .logCouldntStartHttpFmt: "无法启动 HTTP 接收服务：%@",
    .logAnnouncedToHostFmt: "已向 %2$@（%3$@:%4$d）通告接收端口（:%1$d）",
    .logAnnounceFailedFmt: "向 %@ 通告失败（%d/3）：%@",
    .logHotspotActiveFmt: "个人热点已激活 · %@/%d（%@）",
    .logHotspotGone: "个人热点网络接口已断开",
    .logPeerAnnouncedFmt: "设备已通告：%@（%@:%d）",
    .logPeerAnnouncedHotspotFmt: "设备通过个人热点通告：%@（%@:%d）",
    .logVerifiedPeerFmt: "已验证设备 %@（%@:%d）",
    .logAnnouncedNoReplyFmt: "%@ 已通告，但 %@:%d 上的 /api/peer/info 未响应",
    .logReceivingBluetoothFmt: "正在通过蓝牙接收来自 %@ 的文件…",
    .logBluetoothCompleteFmt: "蓝牙传输完成：来自 %3$@ 的 %1$d 个文件（%2$@）",
    .logBluetoothCancelledFmt: "已取消来自 %@ 的蓝牙传输",
    .logBluetoothFailedFmt: "来自 %@ 的蓝牙传输失败：%@",
    .logStartingHttpFmt: "正在端口 %d 启动 HTTP 服务器…",
    .logHttpListeningFmt: "HTTP 服务器正在监听端口 %d",
    .logHttpStopped: "HTTP 服务器已停止",
    .logHttpStartedFmt: "HTTP 已启动（:%d）",
    .logUploaded: "上传了",
    .logDownloaded: "下载了",
    .logPeerOfferedFmt: "%@ 请求发送 %d 个文件",
    .logPeerDeclinedFmt: "已拒绝来自 %@ 的传输",
    .logReceivingFromFmt: "正在接收来自 %@ 的文件…",
    .logReceivedFileFmt: "已接收 %@（%@）",
    .logTransferCompleteFmt: "传输完成：%d 个文件，%@",
    .logTransferEndedFmt: "传输结束：%d 个文件，%@",
    .logFtpNotReadyNoModel: "FTP 服务器未就绪（模型未初始化）",
    .logFtpNotReadyStarting: "FTP 服务器未就绪（正在启动）",
    .logStartingFtpFmt: "正在端口 %d 启动 FTP 服务器…",
    .logAnnouncedReceiverFmt: "已向 %2$@:%3$d 通告接收端口（:%1$d）",
    .logBleLinkFailedFmt: "与 %@ 的 BLE 连接失败：%@",
    .logSendFailedFmt: "发送给 %@ 失败：%@",
    .logSentSummaryFmt: "已向 %3$@ 发送 %1$d 个文件（%2$@）",
    .logSentBluetoothSummaryFmt: "已通过蓝牙 L2CAP 向 %3$@ 发送 %1$d 个文件（%2$@）",
    .logBluetoothSendFailedFmt: "通过蓝牙发送给 %@ 失败：%@",
    .errCouldNotAnnounceFmt: "无法向 %@ 发送通告",

    // TransferUI
    .bleErrPeerNotFoundFmt: "%@ 已超出蓝牙范围",
    .bleErrLinkFailedFmt: "蓝牙连接失败：%@",
    .bleErrTimedOutFmt: "蓝牙%@超时",
    .bleErrBusyFmt: "%@ 正在处理另一项传输",
    .bleErrNoResponseFmt: "%@ 未及时响应",
    .bleErrMissingPermFmt: "%@ 缺少热点权限",
    .bleErrDeclinedFmt: "%@ 拒绝了此次传输",
    .bleErrLohsFailed: "Android 设备无法开启热点（请关闭系统热点或检查 Wi-Fi）",
    .bleErrRemotePerm: "对方设备拒绝了附近 Wi-Fi / 位置权限",
    .bleErrRemoteBusy: "对方设备正忙",
    .bleErrRemoteCancelled: "对方已取消传输",
    .bleErrNegotiationFmt: "热点协商错误（%@）",
    .bleErrUnsupportedPair: "附近的 iPhone 可通过 Wi-Fi / AWDL 直接互传，无需热点",
    .bleErrNotReady: "蓝牙尚未就绪",
    .bleErrTurnOnFmt: "请开启蓝牙以连接 %@",
    .bleErrTurnedOff: "蓝牙已关闭",
    .bleErrUnableConnect: "无法连接",
    .bleErrDisconnected: "连接已断开",
    .bleErrServiceMissing: "未找到 MiniFile BLE 服务",
    .bleErrCharsIncomplete: "BLE 特征不完整",
    .bleErrL2capUnavailable: "L2CAP 通道不可用",
    .bleErrUnexpectedHandshakeFmt: "收到来自 %@ 的异常握手响应",
    .bleErrUnexpectedHotspotFmt: "收到来自 %@ 的异常热点响应",
    .bleStepConnect: "连接",
    .bleStepApproval: "确认",
    .bleStepL2capOpen: "L2CAP 通道建立",
    .bleStepWrite: "写入",
    .bleStepHotspotStartup: "热点启动",
    .bleBannerPoweredOff: "开启蓝牙以自动发现附近的 Android 热点设备。",
    .bleBannerUnauthorized: "蓝牙权限未开启 — 请在“设置”中允许蓝牙访问以发现附近设备。",
    .blePhaseConnectingFmt: "正在通过蓝牙连接 %@…",
    .blePhaseWaitingAcceptFmt: "等待 %@ 接受…",
    .blePhaseFallbackHotspotFmt: "蓝牙通道不可用 — 正在请求 %@ 开启热点…",
    .blePhaseStartingHotspotFmt: "正在 %@ 上开启热点…",
    .bleOfferTitleFmt: "%@ 想发送 %d 个文件",
    .bleOfferSubtitleFmt: "%@ · 通过蓝牙 / Wi-Fi — 无需扫码或密码",
    .bleOfferExpiresFmt: "%d 秒后过期",
    .hotspotJoinTitle: "加入热点",
    .hotspotJoinWifiFmt: "加入 Wi-Fi“%@”",
    .hotspotOtherPhone: "对方手机",
    .hotspotSender: "发送方",
    .hotspotHostFallback: "主机",
    .hotspotSubSenderFmt: "连接到 %@ 的临时热点后，传输将自动开始。",
    .hotspotSubReceiverCountFmt: "连接热点以接收来自 %3$@ 的 %1$d 个文件（%2$@）。",
    .hotspotSubReceiverFmt: "连接到 %@ 的临时热点以将文件接收到 Received/。",
    .hotspotSubQr: "加入此热点后返回 Files，应用将自动发现主机。",
    .hotspotNetworkSsid: "网络名称（SSID）",
    .hotspotPassword: "密码",
    .hotspotCopied: "已复制",
    .hotspotCopyPassword: "复制密码",
    .hotspotAutoCopiedHint: "密码已自动复制 — 在“设置 ▸ Wi-Fi”中粘贴即可，或直接用 iPhone 相机扫描 Android 二维码一键加入",
    .hotspotFastestWays: "最快加入方式",
    .hotspotStep1Camera: "打开相机扫描对方屏幕上的 Wi-Fi 二维码一键加入，然后切换回 Files。",
    .hotspotStep2SettingsFmt: "或打开“设置 ▸ Wi-Fi”，加入 %@，粘贴已复制的密码，再返回 Files。",
    .hotspotWaitingWifi: "正在等待 Wi-Fi 连接…",
    .hotspotWaitingWifiSub: "保持 Files 在后台运行，连接成功后传输将自动继续。",
    .hotspotJoinedWaitingFmt: "已加入 Wi-Fi（%@）— 正在等待 %@…",
    .hotspotJoinedConnectingFmt: "已加入 Wi-Fi（%@）— 正在连接…",
    .hotspotVerifyingLink: "正在验证 MiniFile 设备连接…",
    .hotspotReadyReceiveFmt: "已就绪，等待接收（%@）",
    .hotspotAnnouncedSubFmt: "已通告给 %@ — 接收的文件将保存到 Received/。",
    .hotspotCouldntConnectYet: "暂未连接成功",
    .hotspotCopyAndSettings: "复制密码并打开设置",
    .hotspotRetryConnection: "重试连接",
    .hotspotJoinedConnectNow: "我已加入 Wi-Fi — 立即连接",
    .hotspotTimeoutAnnouncedFmt: "已加入 %@，但传输尚未开始。请点击“重试连接”。",
    .hotspotTimeoutJoinFmt: "等待加入 %@ 超时。请点击“立即连接”重试。",
    .hotspotDeferReturnToFiles: "请返回 Files 以开始传输。",
    .hotspotRetryingNearby: "正在自动重试 — 请保持两台手机靠近。",
    .hotspotStillRetryingFmt: "%@ — 仍在重试。",
    .hotspotStartingServerRetry: "正在启动传输服务 — 每秒自动重试。",
    .hotspotHostNotAnsweringFmt: "已加入 Wi-Fi（%@），但 %@ 尚未响应 — 仍在重试。",
    .hotspotLookingRetry: "正在该热点中查找 Files 主机 — 正在重试。",
    .hotspotNoHostRespondedFmt: "已加入 Wi-Fi（%@），但暂无 Files 主机响应 — 仍在重试。",
    .hotspotDirectTitle: "热点直连",
    .hotspotQrWifi: "Wi-Fi 二维码",
    .hotspotQrFiles: "Files 二维码",
    .hotspotQrBrowser: "浏览器",
    .hotspotQrModeLabel: "二维码模式",
    .hotspotActiveFmt: "热点已激活 · %@",
    .hotspotWaitingInterface: "正在等待个人热点接口…",
    .hotspotReachablePortFmt: "Files 已在端口 %d 就绪。",
    .hotspotStartingReceiver: "正在启动 Files 接收服务…",
    .hotspotTurnOnHint: "请开启“设置 ▸ 个人热点”。首台设备加入后 iOS 将启用热点网络。",
    .hotspotFilesQrHint: "在已加入此 iPhone 个人热点的设备上，使用 Files 的“扫码加入”扫描此二维码。",
    .hotspotBrowserQrHint: "加入此 iPhone 个人热点后，用任意相机扫码或在浏览器中打开。",
    .hotspotJoinSsidFmt: "加入“%@”",
    .hotspotGuideStep1: "1. 打开“设置 ▸ 个人热点”（若 Android 搜索不到 5 GHz/6 GHz，请开启“最大兼容性”）。",
    .hotspotGuideStep2Fmt: "2. 用 Android 或 iPhone 相机扫描此二维码，一键加入“%@”。",
    .hotspotGuideStep3: "3. 在对方手机上打开 Files，设备将在下方自动配对。",
    .hotspotEditInfo: "编辑热点信息",
    .hotspotSetupTitle: "设置 Wi-Fi 二维码",
    .hotspotSetupHint: "iOS 不允许应用读取个人热点密码。只需在此保存一次（可在“设置 ▸ 个人热点”查看），即可随时生成相机扫码用的 Wi-Fi 二维码。",
    .hotspotSsidLabel: "热点名称（SSID）",
    .hotspotSsidMatchesHint: "对应“设置 ▸ 通用 ▸ 关于本机 ▸ 名称”。",
    .hotspotWifiPasswordLabel: "Wi-Fi 密码",
    .hotspotPasswordPlaceholder: "8–63 个字符",
    .a11yHidePassword: "隐藏密码",
    .a11yShowPassword: "显示密码",
    .hotspotSaveShowQr: "保存并显示 Wi-Fi 二维码",
    .hotspotCopyUrl: "复制链接",
    .hotspotJoinedDevices: "已加入的设备",
    .hotspotJoinedEmptyIdle: "加入此 iPhone 个人热点的设备会显示在这里。",
    .hotspotJoinedEmptyWaiting: "正在等待已加入设备上的 Files… 请在对方手机上打开 Files。",
    .hotspotIphoneTipTitle: "iPhone ↔ iPhone 无需开启热点",
    .hotspotIphoneTipBody: "保持 Wi-Fi 和蓝牙开启，附近的 iPhone 即使没有路由器也会通过点对点 Wi-Fi（AWDL）自动出现。",
    .hotspotScanQrInstead: "要加入 Android 热点？改用扫码加入",
    .qrDefaultTitle: "扫码加入",
    .qrModeWifiHotspot: "Wi-Fi 热点",
    .qrModeDeviceAddress: "设备地址",
    .a11yTorchOff: "关闭手电筒",
    .a11yTorchOn: "打开手电筒",
    .qrPreparingCamera: "正在准备相机…",
    .qrPointAtCode: "对准 MiniFile 或 Wi-Fi 热点二维码",
    .qrCameraOffTitle: "相机权限已关闭",
    .qrCameraOffMsg: "请在“设置”中开启相机权限以扫描二维码，或在下方选择二维码截图 / 手动输入。",
    .qrOpenSettings: "打开设置",
    .qrCameraUnavailableTitle: "相机不可用",
    .qrCameraUnavailableMsg: "可从相册选择二维码图片、从剪贴板粘贴链接，或在下方手动输入热点或 IP 信息。",
    .qrPhotoBtn: "二维码图片",
    .qrClipboardNoText: "剪贴板中没有文本。",
    .qrHideManual: "隐藏手动输入",
    .qrEnterManually: "手动输入",
    .qrConnectionType: "连接方式",
    .qrSsidPlaceholder: "热点 Wi-Fi 名称（SSID）",
    .qrPasswordPlaceholder: "密码（开放网络可留空）",
    .qrWpa3Toggle: "WPA3-Personal (SAE)",
    .qrContinueGuide: "继续前往 Wi-Fi 加入向导",
    .qrAddressPlaceholder: "例如 172.20.10.1:8080 或 http://192.168.43.1:8080",
    .qrConnectAddress: "连接到该地址",
    .qrCouldntLoadImage: "无法加载所选图片。",
    .qrNoCodeFound: "该图片中未识别到二维码。",
    .qrUnrecognized: "无法识别的二维码：需要 MiniFile 链接、WIFI: 二维码或 http:// 地址。",

    // HTTP WebUI & /browse
    .webPcCompanion: "电脑网页端",
    .webLock: "锁定",
    .webUploadFiles: "上传文件",
    .webUploadFolder: "上传文件夹",
    .webNewFolder: "新建文件夹",
    .webDownloadZip: "打包下载 ZIP",
    .webRefresh: "刷新",
    .webSelectAll: "全选",
    .webColName: "名称",
    .webColSize: "大小",
    .webColModified: "修改时间",
    .webFolderEmpty: "此文件夹为空",
    .webFolderEmptyDrop: "此文件夹为空 — 拖放文件到此处即可上传",
    .webDropPrompt: "拖放文件或文件夹以上传",
    .webUploads: "上传队列",
    .webMinimize: "最小化",
    .webEnterPin: "输入 PIN 码",
    .webEnterPinDesc: "请输入 iPhone 上 MiniFile 应用中显示的 PIN 码。",
    .webUnlock: "解锁",
    .webErrEnterPin: "请输入 PIN 码。",
    .webErrTooManyAttempts: "尝试次数过多，请稍后再试。",
    .webErrIncorrectPin: "PIN 码不正确，请重试。",
    .webErrNetwork: "网络错误 — MiniFile 应用是否仍处于打开状态？",
    .webErrNetworkPhone: "网络错误 — iPhone 上的 MiniFile 应用是否仍处于打开状态？",
    .webErrRequestFailed: "请求失败（HTTP {status}）",
    .webHome: "主页",
    .webDownloadAsZip: "打包下载为 ZIP",
    .webDownload: "下载",
    .webActions: "操作",
    .webErrNameEmpty: "名称不能为空。",
    .webErrNameInvalid: "名称包含无效字符。",
    .webRenamedTo: "已重命名为“{name}”",
    .webDeleteTitle: "删除 {label}？",
    .webDeleteConfirmSingle: "这将从 iPhone 永久移除所选项目，且无法撤销。",
    .webDeleteConfirmMulti: "这将从 iPhone 永久移除所选项目，且无法撤销。",
    .webDeletedOne: "已删除 {n} 个项目",
    .webDeletedMany: "已删除 {n} 个项目",
    .webFolderCreated: "文件夹已创建",
    .webItemsCount: "{n} 个项目",
    .webErrReadOnly: "此设备当前为只读模式。",
    .webNetworkErrorShort: "网络错误",
    .webUploadedOne: "已上传 {n} 个文件",
    .webUploadedMany: "已上传 {n} 个文件",
    .webFailedSuffix: "，{n} 个失败",
    .webUploadingProgress: "正在上传第 {cur}/{total} 个 · {pct}% · {loaded} / {size}",
    .webUploadedSummary: "已上传 {done}/{total} 个",
    .webWaiting: "等待中",
    .webCanceled: "已取消",
    .webFailedPrefix: "失败：",
    .webDropToPrefix: "上传到 ",
    .webErrDropRead: "无法读取拖放的项目：",
    .webBrowseDownloadFolder: "下载文件夹 (.zip)",
    .webBrowseFullUi: "完整网页端",
    .webBrowseParentFolder: "上一级文件夹",
    .webBrowseDownloadLink: "下载",
    .webErrAlreadyExists: "同名文件或文件夹已存在。",
    .webErrAccessDenied: "访问被拒绝。",
    .webErrNotAFolder: "目标路径不是文件夹。",
    .webErrNoSpace: "存储空间不足。",
    .webErrNoFiles: "未找到可上传的文件。",
    .webErrNotFound: "找不到该项目。",
    .webErrNotEmpty: "文件夹非空。",
    .webErrTooLarge: "文件或请求过大。",
    .netErrClosed: "连接已关闭",
    .netErrTimeout: "连接超时",
    .netErrLineTooLong: "协议行过长",
    .netErrConnectFailedFmt: "连接失败：%@",
    .netErrLocalNetworkDenied: "“文件”的本地网络权限已关闭。请前往“设置 > 隐私与安全性 > 本地网络”开启后重试。",
    .ftpErrTlsRequiredFmt: "该 FTP 服务器只接受加密的 FTPS（FTP over TLS）连接，“文件”暂不支持。请在服务器上允许普通 FTP 后重试。（%@）",
    .ftpErrSshPort: "该地址是 SSH / SFTP 服务器，而不是 FTP。请使用服务器的 FTP 端口（通常为 21）。",
    .a11yQrCode: "二维码",
    .qrUnavailable: "二维码不可用",
    .hotspotAndroidFallback: "Android 热点",

    // Photos / Gallery / Media Editors
    .galleryPhotos: "相册",
    .gallerySeeAll: "查看全部",
    .galleryHomeSubtitleNotDetermined: "浏览、发送与编辑你的系统相册",
    .galleryHomeSubtitleLimitedFmt: "受限访问 · %d 项",
    .galleryHomeSubtitleCountFmt: "%d 项",
    .galleryHomeSubtitleDenied: "相册权限未开启 · 轻点挑选照片",
    .galleryEmptyTitle: "暂无照片或视频",
    .galleryEmptyMsg: "系统相册中的照片和视频会显示在这里。",
    .galleryFilterAll: "全部",
    .galleryFilterPhotos: "照片",
    .galleryFilterVideos: "视频",
    .galleryGroupBy: "分组方式",
    .galleryGroupDay: "按日",
    .galleryGroupMonth: "按月",
    .galleryGroupYear: "按年",
    .galleryGroupPlace: "地点",
    .galleryGroupAlbum: "相簿",
    .galleryDensityTitle: "网格密度",
    .galleryDensityLarge: "大",
    .galleryDensityMedium: "中",
    .galleryDensitySmall: "小",
    .galleryVideoSortRecent: "最新",
    .galleryVideoSortLargest: "最大",
    .galleryVideoSortLongest: "最长",
    .galleryToday: "今天",
    .galleryYesterday: "昨天",
    .galleryNoLocation: "无位置信息",
    .galleryNearCoordsFmt: "%@ 附近",
    .gallerySeeAllCountFmt: "查看全部 %d 项",
    .galleryRenamePlace: "重命名地点",
    .galleryPlaceNamePlaceholder: "地点名称",
    .galleryPermTitle: "访问你的相册",
    .galleryPermBody:
      "按时间或地点浏览系统相册，将原图直接发送到附近设备，或进行轻量裁切与剪辑。",
    .galleryPermContinue: "继续",
    .galleryPermPickInstead: "仅挑选照片",
    .galleryPermDeniedTitle: "未开启相册权限",
    .galleryPermDeniedBody:
      "在系统设置中开启相册权限即可浏览完整相册，也可以无需授权直接挑选照片发送或导入。",
    .galleryPermOpenSettings: "打开设置",
    .galleryPermPickPhotos: "挑选照片…",
    .galleryLimitedBannerFmt: "受限访问 · %d 项",
    .galleryManage: "管理",
    .gallerySelectMorePhotos: "选择更多照片…",
    .galleryAllowFullAccess: "允许完全访问",
    .galleryEdit: "编辑",
    .gallerySaveToPhotos: "保存到相册",
    .galleryImportFromPhotos: "从相册导入",
    .gallerySendSourceTitleFmt: "发送到 %@",
    .gallerySendSourceFiles: "文件",
    .gallerySendSourceFilesSub: "从文件管理器中选取文档或文件夹",
    .gallerySendSourcePhotos: "相册",
    .gallerySendSourcePhotosSub: "无需全库权限即可挑选照片或视频",
    .galleryExportOptionsTitle: "导出选项",
    .galleryFormatOriginal: "原格式",
    .galleryFormatCompatible: "兼容性最佳",
    .galleryFormatOriginalSub: "保留 HEIC / MOV 原始画质",
    .galleryFormatCompatibleSub: "转换为 JPEG / H.264 MP4",
    .galleryLocationKept: "保留位置",
    .galleryLocationRemoved: "已去位置",
    .galleryRemoveLocation: "移除位置信息",
    .galleryIncludeLiveVideo: "包含实况照片视频",
    .galleryPreparingItemsFmt: "正在准备 %d 项",
    .galleryDownloadingCloudFmt: "正在从 iCloud 下载 %d / %d",
    .galleryKeepFilesOpen: "准备期间请保持 Files 在前台",
    .gallerySavedToPhotosFmt: "已保存 %d 项到相册",
    .galleryOnlyMediaCanSave: "仅照片和视频可保存到系统相册",
    .galleryNotEnoughSpaceFmt: "可用空间不足（需要 %@，剩余 %@）",
    .galleryDestPhotosSub: "将照片和视频保存到系统相册",
    .galleryItemUnavailable: "此项目已不可用",
    .galleryCloudOffline: "无法从 iCloud 下载，请检查网络连接。",
    .galleryDetailsResolution: "分辨率",
    .galleryDetailsDuration: "时长",
    .galleryDetailsLocation: "地点",
    .galleryDetailsCaptured: "拍摄时间",
    .galleryEditSaveCopy: "另存副本",
    .galleryEditSaveOverwrite: "保存修改",
    .galleryEditSaveOverwriteSub: "可在系统相册中一键还原",
    .galleryEditLivePhotoNotice: "保存对实况照片的编辑将仅保留静图并关闭实况效果。",
    .galleryEditRotate: "旋转",
    .galleryEditFlip: "翻转",
    .galleryEditCrop: "裁切",
    .galleryEditTrim: "修剪",
    .galleryEditCut: "删中段",
    .galleryEditClearCut: "清除中段",
    .galleryEditMute: "静音",
    .galleryEditUnmute: "保留声音",
    .galleryEditAspectFree: "自由",
    .galleryEditAspectOriginal: "原比例",
    .galleryEditActualCutFmt: "实际删除：%@ – %@（已对齐关键帧）",
    .galleryEditKeyframesAligned: "关键帧对齐 · 无损导出",
    .galleryEditCropReencodeNote: "画面裁切将重新编码视频",
    .galleryEditClipTooShort: "片段过短，无法无损修剪",
    .galleryEditVideoUnsupported: "不支持编辑此视频格式",
    .galleryEditDiscardTitle: "放弃编辑？",
    .galleryEditDiscardMsg: "未保存的修改将会丢失。",
    .galleryEditSavedCopy: "已保存编辑副本",
    .galleryEditSaved: "已保存修改",
    .galleryEditFailedFmt: "保存编辑失败：%@",
    .settingsPhotosHeader: "相册",
    .settingsPhotosShowOnHome: "在首页显示相册",
    .settingsPhotosDefaultGroup: "默认分组",
    .settingsPhotosExportFormat: "导出格式",
    .settingsPhotosRemoveLocation: "导出时移除位置信息",
    .settingsPhotosIncludeLiveVideo: "包含实况照片视频",
    .settingsPhotosOnlinePlaces: "使用在线地名精修",
    .settingsPhotosOnlinePlacesSub: "将舍入后的约 1 km 坐标发送给 Apple 以解析区县地名",
    .settingsPhotosOfflineHint:
      "地点分组默认使用内置离线城市字典；除非开启上方开关，否则零网络请求。",
    .galleryErrNoItemsSelected: "未选择任何项目",
    .galleryErrDecodeFailed: "无法解码图片",
    .galleryErrEncodeFailed: "无法写出编辑后的图片",
    .galleryErrVideoExportUnavailable: "当前设备不支持视频导出",
    .galleryErrVideoExportFailed: "视频导出未完成",
    .galleryErrNoEditsToApply: "没有需要保存的修改",
    .galleryEditKeyframesUnavailable: "未能定位视频关键帧，无法执行无损中段剪切",

    // iCloud Server
    .serverICloudTitle: "iCloud",
    .serverICloudSubtitle: "云盘与照片",
    .modalAddServerICloudSub: "iCloud 云盘与 iCloud 照片",
    .icloudSignInTitle: "登录 iCloud",
    .icloudReauthTitle: "重新登录 iCloud",
    .icloudAccountNamePlaceholder: "账号名称（可选）",
    .icloudAppleId: "Apple ID",
    .icloudPassword: "密码",
    .icloudPasswordNotSaved: "密码不会保存在此设备上。",
    .icloudRegion: "区域",
    .icloudRegionAuto: "自动",
    .icloudRegionGlobal: "全球",
    .icloudRegionChina: "中国大陆",
    .icloudSigningIn: "正在登录 iCloud…",
    .icloudContinue: "继续",
    .icloud2faTitle: "双重认证",
    .icloud2faPushHint: "请输入受信任 Apple 设备上显示的 6 位验证码。",
    .icloud2faChinaSwitchHint: "此账号使用中国大陆 iCloud 服务，请输入新的验证码以完成登录。",
    .icloud2faSmsHintFmt: "请输入发送至 %@ 的 6 位验证码。",
    .icloud2faCode: "验证码",
    .icloudVerify: "验证",
    .icloudResendPush: "重新发送到 Apple 设备",
    .icloudUseSms: "改用短信验证码",
    .icloudSelectPhone: "选择受信任的电话号码",
    .icloudAdpTitle: "请在 Apple 设备上批准",
    .icloudAdpDesc:
      "此账号已开启高级数据保护。请在受信任的 Apple 设备上批准网页访问，并确认已开启“在网页上访问 iCloud 数据”。",
    .icloudApprovePcsAction: "批准访问",
    .icloudWebAccessDisabled: "已关闭网页访问。请在 Apple 设备的 iCloud 设置中开启“在网页上访问 iCloud 数据”。",
    .icloudFido2Unsupported: "暂不支持仅使用硬件安全密钥登录的账号。",
    .icloudInvalidCredentials: "Apple ID 或密码不正确。",
    .icloudInvalid2faCode: "验证码不正确，请重试。",
    .icloudSessionExpired: "iCloud 登录已过期，请重新登录",
    .icloudPhotosReadOnly: "iCloud 照片为只读",
    .icloudRootReadOnly: "请打开 iCloud Drive 以新建或上传文件",
    .icloudEmptyFileUnsupported: "iCloud Drive 不支持上传空文件。",
    .icloudUntrustedHost: "已阻止连接到不受信任的主机。",
    .icloudSharedAlbumsLoadFailed: "无法加载共享相簿",
    .icloudSharedAlbumsLoadFailedMsg: "轻点“重试”以重新加载共享相簿。",
    .toastAddedICloudFmt: "已添加 %@",
    .toastSignedInICloudFmt: "已登录 %@",
    .modalRemoveICloudTitle: "移除 iCloud 账号？",
    .modalRemoveICloudMessage: "将从此设备移除此 iCloud 服务器并清除已保存的会话，不会影响云端文件。",
    .deleteBodyICloud: "iCloud Drive 中的项目将移至“最近删除”。",
    .icloudReauthAction: "重新认证",
    .icloudServiceUnavailable: "iCloud 服务暂时不可用，请稍后重试。",
    .icloudRequestFailedFmt: "iCloud 请求失败（HTTP %d），请重试。",
    .icloudUnexpectedResponse: "收到来自 iCloud 的异常响应，请重试。",
    .icloudUploadDiskSpaceFmt: "此设备剩余空间不足，无法准备上传（%@）。",
    .icloudPcsApprovedFmt: "已批准 %@ 的 iCloud 访问",
  ]

  // MARK: - Japanese (ja)

  private static let jaTable: [L10nKey: String] = [
    // Common
    .ok: "OK",
    .cancel: "キャンセル",
    .close: "閉じる",
    .done: "完了",
    .save: "保存",
    .delete: "削除",
    .remove: "削除",
    .rename: "名前を変更",
    .copy: "コピー",
    .cut: "切り取り",
    .paste: "ペースト",
    .create: "作成",
    .add: "追加",
    .connect: "接続",
    .disconnect: "接続解除",
    .retry: "再試行",
    .clear: "消去",
    .export: "書き出し",
    .share: "共有",
    .open: "開く",
    .send: "送信",
    .sendEllipsis: "送信…",
    .accept: "許可",
    .decline: "拒否",
    .select: "選択",
    .all: "すべて",
    .none: "選択解除",
    .more: "その他",
    .info: "情報",
    .reset: "リセット",
    .go: "移動",
    .folder: "フォルダ",
    .file: "ファイル",
    .unknown: "不明",
    .on: "オン",
    .off: "オフ",
    .toggle: "切り替え",
    .live: "接続中",
    .running: "稼働中",
    .workingEllipsis: "処理中…",
    .loadingEllipsis: "読み込み中…",
    .searchingEllipsis: "検索中…",
    .calculatingEllipsis: "計算中…",
    .preparingEllipsis: "準備中…",
    .connectingEllipsis: "接続中…",
    .scanningEllipsis: "スキャン中…",
    .testingEllipsis: "テスト中…",
    .verifyingEllipsis: "検証中…",
    .signingInEllipsis: "サインイン中…",
    .cancelled: "キャンセルしました",
    .readOnly: "読み取り専用",
    .readOnlyLower: "読み取り専用",
    .root: "ルート",
    .onMyIphone: "この iPhone 内",
    .receivedLabel: "受信済み",

    // Language Selector
    .settingsLanguageHeader: "言語",
    .langSystemDefault: "システムに従う",
    .settingsLanguageHint: "アプリ全体と内蔵 HTTP Web UI に再起動なしで即座に反映されます。",

    // Main Tabs
    .tabBrowse: "ブラウズ",
    .tabTransfer: "転送",
    .tabSettings: "設定",

    // Core
    .opMoving: "移動中",
    .opCopying: "コピー中",
    .opDeleting: "削除中",
    .opCompressing: "圧縮中",
    .opExtracting: "展開中",
    .opImporting: "読み込み中",
    .opPreparing: "準備中",
    .opSaving: "保存中",
    .opExportingFmt: "%@ を書き出し中",
    .opMovedVerb: "移動完了",
    .opCopiedVerb: "コピー完了",
    .opDeletedVerb: "削除完了",
    .errCannotMoveIntoSelfFmt: "「%@」を自身の内部へ移動できません",
    .errCannotCopyIntoSelfFmt: "「%@」を自身の内部へコピーできません",
    .errFileNameEmpty: "ファイル名を入力してください",
    .errInvalidFileName: "ファイル名が無効です",
    .errInvalidFolderName: "フォルダ名が無効です",
    .errFileNameSlashes: "ファイル名にスラッシュは使用できません",
    .errFileNameInvalidChars: "ファイル名に無効な文字が含まれています",
    .errFileNameTooLongFmt: "ファイル名が長すぎます（最大 %d バイト）",
    .incomingSummaryItemOne: "1 項目",
    .incomingSummaryItemsFmt: "%d 項目",
    .incomingSummaryFolderOne: "1 フォルダ",
    .incomingSummaryFoldersFmt: "%d フォルダ",
    .incomingQuickCurrentFmt: "現在：%@",
    .incomingSavedSingleFmt: "%@ を %@ に保存しました",
    .incomingSavedSingleFailedFmt: "%@ を %@ に保存しました（%d 件失敗）",
    .incomingSavedMultiFmt: "%d 項目を %@ に保存しました",
    .incomingSavedMultiFailedFmt: "%d 項目を %@ に保存しました（%d 件失敗）",
    .incomingSaveFailedFmt: "保存に失敗しました：%@",
    .incomingNothingSaved: "保存されませんでした",
    .vfsNotFoundFmt: "見つかりません：%@",
    .vfsAlreadyExistsFmt: "すでに存在します：%@",
    .vfsNotADirectoryFmt: "フォルダではありません：%@",
    .vfsIsADirectoryFmt: "フォルダです：%@",
    .vfsNotEmptyFmt: "フォルダが空ではありません：%@",
    .vfsInvalidNameFmt: "無効な名前：%@",
    .vfsAccessDeniedFmt: "アクセスが拒否されました：%@",
    .vfsPathTraversalFmt: "共有ルートの外を参照するパスです：%@",
    .vfsReadOnly: "この場所は読み取り専用です",
    .vfsUnsupportedFmt: "未対応の操作：%@",
    .hotspotPassEmpty: "「設定 ▸ インターネット共有」の Wi-Fi パスワードを入力してください。",
    .hotspotPassTooShort: "Wi-Fi パスワードは 8 文字以上で入力してください。",
    .hotspotPassTooLong: "Wi-Fi パスワードは 63 文字以内で入力してください。",
    .hotspotPassInvalidChars: "標準の ASCII 英数字と記号のみを使用してください（絵文字・アクセント記号は不可）。",

    // AppModel
    .toastCouldntOpenFmt: "%@ を開けませんでした",
    .toastUnavailableFmt: "%@ は利用できません：%@",
    .toastMountedFmt: "%@ をマウントしました",
    .toastCouldNotMountFmt: "フォルダをマウントできませんでした：%@",
    .toastRemovedFromFavorites: "お気に入りから削除しました",
    .toastAddedToFavorites: "お気に入りに追加しました",
    .toastAnotherOpRunning: "別の操作を実行中です",
    .toastAlreadyExistsFmt: "すでに存在します：%@",
    .toastCreatedFmt: "%@ を作成しました",
    .toastExtractedToFolderFmt: "%d 項目を %@ に展開しました",
    .toastExtractedFmt: "%d 項目を展開しました",
    .opSummaryBaseOneFmt: "%@（%d 項目）",
    .opSummaryBaseManyFmt: "%@（%d 項目）",
    .opSummarySkippedFmt: "・スキップ %d 件",
    .opSummaryFailedFmt: "・失敗 %d 件：%@",

    // LuminousDesignSystem
    .storageUsedCaps: "使用済",
    .deleteBodyDrive: "項目は Google Drive のゴミ箱に移動されます。",
    .deleteBodyPermanent: "この操作は取り消せません。",
    .deleteFolderTitle: "フォルダを削除しますか？",
    .deleteFileTitle: "ファイルを削除しますか？",
    .deleteItemsTitleFmt: "%d 項目を削除しますか？",
    .deleteItemsConfirmFmt: "%d 項目を削除",
    .deleteMoreFmt: " 他 %d 件",
    .deleteSelectedItemsFmt: "選択中の %d 項目",
    .deleteItemsCountSizeFmt: "%d 項目 · %@",
    .deleteItemsSelectedFmt: "%d 項目を選択中",

    // RootView / HomeView / FavoritesView
    .statusServerLive: "サーバー稼働中",
    .statusBleReady: "BLE 待機中",
    .statusHidden: "非公開",
    .a11yTransferStatus: "転送ステータス",
    .storageUsageSummaryFmt: "%@ / %@ 使用中 · 空き %@",
    .storageTapToBrowse: "タップしてローカルストレージをブラウズ",
    .legendUsed: "使用中",
    .legendLocal: "ローカル",
    .legendReceived: "受信済み",
    .quickNewFolder: "新規フォルダ",
    .quickImport: "読み込み",
    .quickAddServer: "サーバー追加",
    .quickUsbMount: "USB / マウント",
    .sectionFavorites: "お気に入り",
    .favoritesManage: "管理",
    .favoritesEmptyTitle: "お気に入りはありません",
    .favoritesEmptySubtitle: "ブラウズ画面でフォルダに星を付けるとすぐアクセスできます。",
    .favoritesRestoreDefaults: "デフォルトを復元",
    .favoritesReceivedSubtitle: "/Received · 受信したファイル",
    .sectionServers: "サーバー",
    .serversConnectedCountFmt: "%d 件接続済み",
    .serverDriveSubtitle: "アカウントを接続",
    .serverCloudBadge: "クラウド",
    .serverFtpTitle: "FTP サーバー",
    .serverFtpSubtitle: "ホストまたは NAS を追加",
    .actionRemoveAccount: "アカウントを削除",
    .actionEditServer: "サーバーを編集",
    .actionDeleteServer: "サーバーを削除",
    .actionUnmount: "マウント解除",
    .sectionExternal: "外部ストレージ",
    .externalMountedSubtitle: "マウント済みフォルダ · USB / SMB / iCloud",
    .externalAddFolderOrUsb: "フォルダまたは USB ドライブを追加…",
    .externalFooterHint:
      "ファイル、iCloud Drive、SMB 共有、USB OTG ドライブのフォルダは再起動後もマウントが維持されます。",
    .modalNewFolderTitle: "新規フォルダ",
    .modalNewFolderInFmt: "%@ 内にフォルダを作成します。",
    .modalFolderNamePlaceholder: "フォルダ名",
    .modalNewFolderDefault: "新規フォルダ",
    .modalAddServerTitle: "サーバーを追加",
    .modalAddServerMessage: "リモートストレージを Files に直接接続します。",
    .modalAddServerFtpSub: "ローカル NAS またはリモート FTP ホストに接続",
    .modalAddServerDriveSub: "OAuth でサインインまたはトークンを貼り付け",
    .modalRenameFavoriteTitle: "お気に入りの名前を変更",
    .modalNamePlaceholder: "名前",
    .modalRemoveFavoriteTitle: "お気に入りから削除しますか？",
    .modalRemoveFavoriteMessage: "ショートカットのみが削除され、元のファイルは残ります。",
    .modalUnmountTitle: "外部フォルダのマウントを解除しますか？",
    .modalUnmountMessage: "元のドライブや共有上のファイルはそのまま残ります。",
    .modalUnmountSubtitle: "外部マウント場所",
    .toastUnmountedFmt: "%@ のマウントを解除しました",
    .modalDeleteFtpTitle: "FTP サーバーを削除しますか？",
    .modalDeleteFtpMessage: "このサーバーの保存済み認証情報がデバイスから削除されます。",
    .toastRemovedFmt: "%@ を削除しました",
    .modalRemoveDriveTitle: "Google Drive を削除しますか？",
    .modalRemoveDriveMessage: "Files からアカウントを切断します。クラウド上のファイルには影響しません。",
    .toastImportedToReceivedFmt: "%d 項目を Received に読み込みました",
    .actionMoveUp: "上へ移動",
    .actionMoveDown: "下へ移動",
    .actionRemoveFromFavorites: "お気に入りから削除",
    .actionAddToFavorites: "お気に入りに追加",
    .favoritesEmptySheetTitle: "お気に入りなし",
    .favoritesEmptySheetSubtitle: "ブラウズ画面でフォルダやファイルに星を付けるとワンタップで開けます。",
    .clipboardItemsMoveFmt: "移動待ち %d 項目",
    .clipboardItemsCopyFmt: "コピー待ち %d 項目",
    .clipboardPasteHere: "ここにペースト",
    .clipboardPasteToReceived: "Received にペースト",

    // BrowserView / PropertiesSheet / DestinationPicker
    .sortName: "名前",
    .sortSize: "サイズ",
    .sortDate: "日付",
    .sortType: "種類",
    .sortSummaryFmt: "並び替え：%@ %@",
    .sortByTitle: "並び替え",
    .sortAscending: "昇順",
    .sortFoldersFirst: "フォルダを先頭に表示",
    .sortShowHidden: "隠しファイルを表示",
    .searchInFolderPlaceholder: "このフォルダ内を検索",
    .a11ySearchFolder: "フォルダを検索",
    .selectedCountFmt: "%d 件選択",
    .actionInvert: "選択反転",
    .actionCopyToEllipsis: "コピー先を選択…",
    .actionMoveToEllipsis: "移動先を選択…",
    .actionShareEllipsis: "共有…",
    .toastCutItemsFmt: "%d 項目を切り取りました — フォルダを開いてペーストしてください",
    .toastCopiedItemsFmt: "%d 項目をコピーしました — フォルダを開いてペーストしてください",
    .toastCopiedNameFmt: "%@ をコピーしました",
    .toastCutNameFmt: "%@ を切り取りました",
    .toastRenamedToFmt: "%@ に名前を変更しました",
    .toastImportedFmt: "%d 項目を読み込みました",
    .browserResultsCountFmt: "%d 件の結果",
    .browserItemOne: "1 項目",
    .browserItemsCountFmt: "%d 項目",
    .emptyLocationUnavailable: "場所を利用できません",
    .emptyLocationUnavailableMsg: "ドライブを再接続するか、サーバー設定を確認してください。",
    .emptyCouldntLoadFolder: "フォルダを読み込めませんでした",
    .emptyNoResults: "結果が見つかりません",
    .emptyNoResultsMsg: "別のファイル名で試すか、フィルタを解除してください。",
    .emptyFolderTitle: "空のフォルダ",
    .emptyFolderMsg: "フォルダやファイルを作成して始めましょう。",
    .actionNewFile: "新規ファイル",
    .actionImportFiles: "ファイルを読み込む",
    .a11yListView: "リスト表示",
    .a11yGridView: "グリッド表示",
    .dockMove: "移動",
    .dockArchive: "圧縮",
    .dockCopyTo: "コピー先",
    .actionCompressZip: "ZIP に圧縮",
    .actionExtractHere: "ここに展開",
    .actionExportAs: "書き出し形式",
    .actionSendToDeviceEllipsis: "デバイスへ送信…",
    .actionProperties: "プロパティ",
    .modalNewFileTitle: "新規ファイル",
    .modalFileNamePlaceholder: "ファイル名",
    .modalOpenInTextEditor: "テキストエディタで開く",
    .modalCompressMessageFmt: "%2$@ に %1$d 項目をアーカイブします。",
    .modalArchiveNamePlaceholder: "アーカイブ名",
    .modalCreateZip: "ZIP を作成",
    .propertiesCopyPath: "パスをコピー",
    .toastPathCopied: "パスをコピーしました",
    .propertiesLocationCaps: "場所",
    .propertiesSizeTypeCaps: "サイズ · 種類",
    .propertiesModifiedCaps: "更新日時",
    .propertiesKindCaps: "種別",
    .propertiesRemoteIdCaps: "リモート ID",
    .propertiesChecksumsCaps: "チェックサム",
    .checksumVerified: "一致",
    .checksumMismatch: "不一致",
    .checksumVerifyPlaceholder: "期待するハッシュ値を検証（MD5 または SHA-256）",
    .checksumCalculateBtn: "MD5 と SHA-256 を計算",
    .toastHashCopiedFmt: "%@ をコピーしました",
    .a11yCopyHashFmt: "%@ をコピー",
    .destLocations: "場所",
    .destMoveTo: "移動先",
    .destCopyTo: "コピー先",
    .destNoSubfolders: "サブフォルダはありません",
    .destMoveHere: "ここに移動",
    .destCopyHere: "ここにコピー",

    // SaveToFilesSheet
    .saveToFilesTitle: "Files に保存",
    .savingToFmt: "%@ に保存中…",
    .saveRetryBtn: "保存を再試行",
    .saveItemHeader: "保存する項目",
    .saveItemsHeader: "保存する項目",
    .saveItemsReadyFmt: "%d 項目を保存可能",
    .a11yRemoveItemFmt: "%@ を削除",
    .saveDestinationHeader: "保存先",
    .saveBrowseLocationsHeader: "本体と外部ストレージを参照",
    .saveBrowseLocalSub: "フォルダを参照または新規作成",
    .saveExternalSub: "外部フォルダ / USB",
    .saveRemoteHint:
      "「ブラウズ ▸ サーバー」で FTP サーバーや Google Drive を設定するとリモートに直接保存できます。",
    .saveFtpServersHeader: "FTP サーバー",
    .toastCancelledWithCountFmt: "キャンセルしました（%d 件保存済み）",
    .saveErrorUnavailableFmt: "%@ は利用できません。",
    .saveErrorFailed: "ファイルの保存に失敗しました。",
    .saveUseFolder: "このフォルダを選択",
    .saveHere: "ここに保存",
    .saveCreateFolderInFmt: "%@ 内に新しいフォルダを作成します。",
    .saveLocationUnavailableMsg: "ここに保存するには、この場所を再接続または再設定してください。",
    .saveConnectingToFmt: "%@ に接続中…",
    .saveLoadingFolders: "フォルダを読み込み中…",
    .saveCouldntLoadFolders: "フォルダを読み込めませんでした",
    .saveNoSubfoldersMsg: "「ここに保存」をタップするか、新しいサブフォルダを作成してください。",

    // Viewers
    .viewerCantOpenFile: "ファイルを開けません",
    .viewerOpeningFmt: "%@ を開いています…",
    .a11yQuickLook: "クイックルック",
    .viewerUnsavedTitle: "未保存の変更",
    .viewerDiscardMessageFmt: "%@ への変更を破棄しますか？",
    .viewerDiscardBtn: "変更を破棄",
    .viewerKeepEditingBtn: "編集を続ける",
    .pdfInvalid: "無効な PDF です",
    .pdfSearchPlaceholder: "書類内を検索",
    .pdfModeScroll: "スクロール",
    .pdfModePages: "ページ",
    .pdfGoToPageTitle: "ページへ移動",
    .pdfGoToPageMsgFmt: "1 から %d までのページ番号を入力してください。",
    .pdfPagePlaceholder: "ページ",
    .imageUnsupported: "未対応の画像形式です",
    .editorTooLargeReadOnly: "先頭 2 MB のみ表示しています（読み取り専用）。",
    .editorReadOnlyFile: "読み取り専用ファイルです。",
    .editorEditAnyway: "編集する",
    .editorSaveAsTitle: "別名で保存",
    .editorSaveAsEllipsis: "別名で保存…",
    .editorPrettyJson: "JSON 整形",
    .editorFind: "検索",
    .editorWrap: "折り返し",
    .editorMenuView: "表示",
    .editorIncreaseFontFmt: "フォントを大きく（%d pt）",
    .editorDecreaseFontFmt: "フォントを小さく（%d pt）",
    .editorLineNumbers: "行番号",
    .editorWordWrap: "行を折り返す",
    .editorMonospacedFont: "等幅フォント",
    .editorEncoding: "文字エンコーディング",
    .editorLineEndings: "改行コード",
    .editorReplaceWith: "置換後の文字列",
    .editorReplace: "置換",
    .editorStatusBarFmt: "%d 行, %d 列 · 全 %d 行 · %@ · %@",
    .editorModified: "変更あり",
    .toastInvalidJson: "無効な JSON です",
    .toastSaved: "保存しました",
    .toastSaveFailedFmt: "保存に失敗しました：%@",
    .toastSavedAsFmt: "%@ として保存しました",
    .toastSaveAsFailedFmt: "別名保存に失敗しました：%@",
    .archiveSummaryFmt: "%d 項目 · 合計 %@",
    .archiveUnsafeWarning: "安全でないパスを検出しました（Zip-Slip エントリはブロックされます）",
    .archiveExtractHereShort: "ここへ",
    .archiveExtractSelectedFmt: "選択項目を展開（%d）",
    .archiveExtractToFolder: "フォルダに展開",

    // Settings / Feedback / FTP / Drive
    .settingsDeviceHeader: "デバイス",
    .settingsDeviceName: "デバイス名",
    .settingsDeviceNamePlaceholder: "デバイス名",
    .settingsDeviceId: "デバイス ID",
    .settingsDiagnosticsHeader: "診断",
    .settingsDiagLogging: "診断ログ",
    .settingsDiagRecordingFmt: "記録中 · %@",
    .settingsDiagOffSavedFmt: "オフ · %@ 保存済み",
    .toastDiagCopied: "診断ログをコピーしました",
    .toastExportFailedFmt: "書き出しに失敗しました：%@",
    .settingsDiagFooter:
      "トラブルシューティング用にローカル転送・Bluetooth・ホットスポットのイベントを記録します（最大 1 MB）。パスワードやトークンは自動的にマスクされます。",
    .modalClearDiagTitle: "診断ログを消去しますか？",
    .modalClearDiagMessage: "ローカルに記録された転送およびネットワークの診断データがすべて削除されます。",
    .modalClearDiagTarget: "診断ログバンドル",
    .modalClearDiagConfirm: "ログを消去",
    .toastDiagCleared: "診断ログを消去しました",
    .settingsAgentFeedbackHeader: "Agent へのフィードバック",
    .settingsSendFeedback: "Agent にフィードバックを送信",
    .settingsConfigureFeedbackEmail: "タップしてメールアドレスを設定し送信",
    .settingsAboutHeader: "このアプリについて",
    .settingsAppRow: "アプリ",
    .settingsAppValue: "Files（MiniFile iOS 版）",
    .settingsVersionRow: "バージョン",
    .settingsProjectGitHub: "GitHub プロジェクト",
    .feedbackRecipientHeader: "送信先メールアドレス",
    .feedbackInvalidEmail: "有効なメールアドレスを入力してください",
    .feedbackSubjectPrefixHintFmt: "件名には自動的に %@: [%@] プレフィックスが付与されます。",
    .feedbackContentHeader: "フィードバック内容",
    .feedbackTitleOptional: "タイトル（任意）",
    .feedbackDescPlaceholder: "問題の詳細（再現手順、期待する動作、改善提案など）",
    .feedbackAttachmentsHeader: "添付ファイル（任意）",
    .feedbackPickImages: "画像添付を選択",
    .feedbackIncludeRecentLogs: "直近約10分間の診断ログを添付",
    .feedbackIncludeRecentLogsFooter:
      "ログはメモリ内にのみ保持され通常時はディスクに書き込まれません。パスワードやトークンは自動的にマスクされます。",
    .feedbackGmailShareHint:
      "送信先メールアドレスをコピーしました。共有シートで Gmail を選び、宛先に貼り付けて件名を確認してください。",
    .feedbackGmailPreShareNote:
      "標準メール未設定のため共有シートから送信します。送信時に送信先メールアドレスをコピーしますので、Gmail の宛先に貼り付けてください。",
    .feedbackSendBtn: "フィードバックメールを送信",
    .feedbackNavTitle: "Agent へのフィードバック",
    .feedbackSentBanner: "フィードバックを送信しました。",
    .feedbackSavedDraftBanner: "フィードバックを下書きに保存しました。",
    .feedbackSendFailedBanner: "メールの送信に失敗しました。もう一度お試しください。",
    .feedbackNoMailAppBanner:
      "メールアプリを開けませんでした。Gmail をインストールするか、標準メールを設定してください。",
    .toastFeedbackEmailCleared: "送信先メールアドレスを消去しました",
    .toastFeedbackEmailSaved: "送信先メールアドレスを保存しました",
    .toastFeedbackConfigureEmailFirst: "先に有効な送信先メールアドレスを設定してください",
    .toastFeedbackCopied: "フィードバック内容をクリップボードにコピーしました",
    .toastFeedbackNoMailClient: "メールアプリが見つかりません。内容をクリップボードにコピーしました",
    .ftpServerHeader: "サーバー",
    .ftpNameOptional: "名前（任意）",
    .ftpHostOrIp: "ホストまたは IP",
    .ftpPort: "ポート",
    .ftpRemoteFolderOptional: "リモートフォルダ（任意）",
    .ftpLoginHeader: "ログイン",
    .ftpAnonymous: "匿名ログイン",
    .ftpUsername: "ユーザー名",
    .ftpPassword: "パスワード",
    .ftpUtf8Names: "UTF-8 ファイル名",
    .ftpTestConnection: "接続テスト",
    .ftpAddServerTitle: "FTP サーバーを追加",
    .ftpTestConnectedFmt: "接続成功 · %2$@ に %1$d 項目",
    .ftpTestFailedFmt: "接続失敗：%@",
    .driveConnectedAccounts: "接続済みアカウント",
    .toastDisconnectedFmt: "%@ の接続を解除しました",
    .driveSignInGoogle: "Google でサインイン",
    .driveOAuthHint: "Google OAuth 2.0（PKCE）で直接サインインします。クライアント ID の設定は不要です。",
    .driveAdvancedOptions: "詳細オプション",
    .driveCustomIdBadge: "カスタム ID",
    .driveAccountLabel: "アカウントラベル",
    .driveCustomClientId: "カスタム iOS OAuth クライアント ID（任意）",
    .driveClientSecret: "クライアントシークレット（任意）",
    .driveRedirectFmt: "リダイレクト：%@",
    .driveUsePastedToken: "トークン / rclone 設定の貼り付けを使う",
    .drivePasteTokenTitle: "トークン / rclone 設定を貼り付け",
    .driveBackToGoogleSignIn: "Google サインインに戻る",
    .driveAddAccount: "アカウントを追加",
    .drivePasteHint:
      "アクセストークン、`rclone authorize drive` / `minifile gdrive-auth` の JSON 出力、または rclone.conf の [drive] セクションを貼り付けてください。",
    .toastAddedFmt: "%@ を追加しました",
    .driveVerifyFailedFmt: "検証に失敗しました：%@",
    .driveTokenNotFound: "貼り付けたテキストからアクセストークンが見つかりませんでした。",
    .driveSignInCancelled: "サインインがキャンセルされました",
    .driveExportPlainText: "プレーンテキスト",

    // Services / TransferView / PeerTransfer
    .peerEndpointBluetooth: "Bluetooth",
    .peerEndpointNearby: "近く",
    .peerBadgeBluetooth: "Bluetooth",
    .peerBadgeNearbyP2p: "近く（Wi-Fi 不要）",
    .peerBadgeHotspot: "ホットスポット",
    .transferBadgeNearbyP2p: "近く P2P",
    .transferSendingToFmt: "%@ に送信中",
    .transferReceivingFromFmt: "%@ から受信中",
    .transferProgressFilesFmt: "%d/%d ファイル · %@ / %@",
    .transferProgressShortFmt: "%d/%d · %@ / %@",
    .transferNearbyDevices: "近くのデバイス",
    .transferDiscoverableSub: "BLE・LAN・AWDL で検出可能",
    .transferHiddenSub: "近くのデバイスから非公開",
    .transferDiscoverableLabel: "検出を許可",
    .transferLookingForPeers:
      "Bluetooth、Wi-Fi、近く P2P でデバイスを検索中… 相手の端末で Files を開いてください（QR やパスワード不要）。",
    .actionForget: "削除",
    .transferAddByIp: "IP で追加",
    .transferScanNetwork: "ネットワークをスキャン",
    .transferServerTitle: "HTTP・FTP サーバー",
    .transferServerIdleSub: "ブラウザまたは FTP クライアントで共有",
    .transferServerA11y: "HTTP・FTP サーバー",
    .transferShareRootFmt: "共有ルート：%@",
    .transferAwdlHint: "近くの iPhone 同士はピアツーピア Wi-Fi（AWDL）で直接接続できます。",
    .transferConfigAnon: "匿名",
    .transferConfigAuth: "認証あり",
    .transferHttpPort: "HTTP ポート",
    .transferHttpPinOptional: "HTTP PIN（任意）",
    .transferFtpPort: "FTP ポート",
    .transferFtpAnonLogin: "FTP 匿名ログイン",
    .transferFtpUsername: "FTP ユーザー名",
    .transferFtpPassword: "FTP パスワード",
    .transferShareRootLocal: "この iPhone 内 (/)",
    .transferShareRootReceived: "受信済み (/Received)",
    .conflictRename: "名前を変更",
    .conflictOverwrite: "上書き",
    .conflictSkip: "スキップ",
    .approvalOn: "承認必須",
    .approvalAutoAccept: "自動承認",
    .transferSettingsTitle: "転送設定",
    .transferWhenFileExists: "同名ファイルがある場合",
    .transferRequireApproval: "受信前に承認を求める",
    .transferShareRootTitle: "共有ルート",
    .transferActivityLogFmt: "アクティビティログ（%d）",
    .transferClearLog: "ログを消去",
    .transferNoEvents: "転送イベントはまだありません。",
    .modalAddPeerTitle: "IP でデバイスを追加",
    .modalAddPeerMsg: "IP:ポート（例：192.168.1.20:8080）または minifile:// URI を入力してください。",
    .modalForgetPeerTitle: "デバイスを削除しますか？",
    .modalForgetPeerMsg: "次に検出されるまで「近くのデバイス」から除外します。",
    .incomingOfferTitleFmt: "%@ がファイルを送信しようとしています",
    .incomingOfferDetailsFmt: "%d ファイル · %@\n送信元：%@",
    .sendSheetTitle: "デバイスに送信",
    .sendSheetSectionFmt: "%d 項目の送信先",
    .sendSheetLooking:
      "Wi-Fi、近く P2P、Bluetooth で近くの端末を検索中… 相手のデバイスで MiniFile を開いたままにしてください。",
    .sendSheetManualHeader: "手動接続",
    .sendSheetScanThisNetwork: "このネットワークをスキャン",
    .toastNoFilesHostOnWifi:
      "この Wi-Fi 上に Files ホストが見つかりません — 先に Android ホットスポットに参加してください（カメラで QR をスキャン）",
    .toastConnectedReadyFmt: "%@ に接続しました — 送受信の準備完了",
    .toastConnectedFmt: "%@ に接続しました",
    .toastCouldntReadFilesFmt: "選択したファイルを読み込めませんでした：%@",
    .toastReceivedIntoFmt: "%d ファイルを Received/ に受信しました",
    .toastIncomingCancelled: "受信転送がキャンセルされました",
    .toastIncomingEndedFmt: "受信転送が終了しました：%@",
    .toastIncomingEnded: "受信転送が終了しました",
    .toastSendCancelled: "送信をキャンセルしました",
    .toastSentFilesFmt: "%d ファイルを %@ に送信しました",
    .toastSentPartialFmt: "%d 件送信、%d 件失敗：%@",
    .toastSentBluetoothFmt: "Bluetooth 経由で %d ファイルを %@ に送信しました",
    .toastHttpServerFailedFmt: "HTTP サーバーエラー：%@",
    .toastFtpServerFailedFmt: "FTP サーバーエラー：%@",
    .toastCouldntReachFmt: "%@ に接続できませんでした：%@",
    .toastNoDevicesFound: "このネットワーク上にデバイスが見つかりませんでした",
    .toastFoundDevicesFmt: "%d 台のデバイスが見つかりました",
    .toastCouldntConnectFmt: "%@ に接続できませんでした：%@",
    .toastCopiedUrlFmt: "%@ をコピーしました",
    .statusPreparingFiles: "ファイルを準備中…",
    .statusWaitingAcceptFmt: "%@ の承認を待っています…",
    .statusConnectingToFmt: "%@ に接続中…",
    .statusSendingBluetooth: "Bluetooth で送信中…",

    // Activity Log
    .logHotspotReadyFmt: "%@ のホットスポット準備完了：%@",
    .logDiscoverable: "近くのデバイスから検出可能にしました",
    .logHidden: "近くのデバイスから非公開にしました",
    .logFoundOnGatewayFmt: "ホットスポットゲートウェイで %@（%@:%d）を検出",
    .logCouldntStartHttpFmt: "HTTP 受信サーバーを開始できませんでした：%@",
    .logAnnouncedToHostFmt: "%2$@（%3$@:%4$d）へ受信ポート（:%1$d）を通知しました",
    .logAnnounceFailedFmt: "%@ への通知に失敗（%d/3）：%@",
    .logHotspotActiveFmt: "インターネット共有が有効 · %@/%d（%@）",
    .logHotspotGone: "インターネット共有インターフェースが切断されました",
    .logPeerAnnouncedFmt: "ピアが通知：%@（%@:%d）",
    .logPeerAnnouncedHotspotFmt: "インターネット共有経由でピアが通知：%@（%@:%d）",
    .logVerifiedPeerFmt: "%@（%@:%d）を検証しました",
    .logAnnouncedNoReplyFmt: "%@ から通知がありましたが %@:%d の /api/peer/info が応答しません",
    .logReceivingBluetoothFmt: "Bluetooth 経由で %@ から受信中…",
    .logBluetoothCompleteFmt: "Bluetooth 転送完了：%3$@ から %1$d ファイル（%2$@）",
    .logBluetoothCancelledFmt: "%@ からの Bluetooth 転送がキャンセルされました",
    .logBluetoothFailedFmt: "%@ からの Bluetooth 転送に失敗：%@",
    .logStartingHttpFmt: "ポート %d で HTTP サーバーを開始中…",
    .logHttpListeningFmt: "HTTP サーバーがポート %d で待機中",
    .logHttpStopped: "HTTP サーバーを停止しました",
    .logHttpStartedFmt: "HTTP を開始しました（:%d）",
    .logUploaded: "アップロード",
    .logDownloaded: "ダウンロード",
    .logPeerOfferedFmt: "%@ が %d ファイルの送信を要求",
    .logPeerDeclinedFmt: "%@ からの転送を拒否しました",
    .logReceivingFromFmt: "%@ から受信中…",
    .logReceivedFileFmt: "%@ を受信（%@）",
    .logTransferCompleteFmt: "転送完了：%d ファイル、%@",
    .logTransferEndedFmt: "転送終了：%d ファイル、%@",
    .logFtpNotReadyNoModel: "FTP サーバー未準備（モデル未接続）",
    .logFtpNotReadyStarting: "FTP サーバー未準備（起動中）",
    .logStartingFtpFmt: "ポート %d で FTP サーバーを開始中…",
    .logAnnouncedReceiverFmt: "%2$@:%3$d へ受信ポート（:%1$d）を通知しました",
    .logBleLinkFailedFmt: "%@ への BLE 接続に失敗：%@",
    .logSendFailedFmt: "%@ への送信に失敗：%@",
    .logSentSummaryFmt: "%3$@ へ %1$d ファイル（%2$@）を送信しました",
    .logSentBluetoothSummaryFmt: "Bluetooth L2CAP で %3$@ へ %1$d ファイル（%2$@）を送信しました",
    .logBluetoothSendFailedFmt: "%@ への Bluetooth 送信に失敗：%@",
    .errCouldNotAnnounceFmt: "%@ へ通知できませんでした",

    // TransferUI
    .bleErrPeerNotFoundFmt: "%@ は Bluetooth の通信圏外です",
    .bleErrLinkFailedFmt: "Bluetooth 接続に失敗しました：%@",
    .bleErrTimedOutFmt: "Bluetooth の%@がタイムアウトしました",
    .bleErrBusyFmt: "%@ は別の転送を実行中です",
    .bleErrNoResponseFmt: "%@ から時間内に応答がありませんでした",
    .bleErrMissingPermFmt: "%@ にホットスポット権限がありません",
    .bleErrDeclinedFmt: "%@ が転送を拒否しました",
    .bleErrLohsFailed:
      "Android デバイスがホットスポットを開始できませんでした（システムのテザリングをオフにするか Wi-Fi を確認してください）",
    .bleErrRemotePerm: "相手デバイスで近くの Wi-Fi / 位置情報権限が拒否されました",
    .bleErrRemoteBusy: "相手デバイスがビジー状態です",
    .bleErrRemoteCancelled: "相手デバイスによりキャンセルされました",
    .bleErrNegotiationFmt: "ホットスポット交渉エラー（%@）",
    .bleErrUnsupportedPair: "近くの iPhone 同士はホットスポットなしで Wi-Fi / AWDL 直接接続できます",
    .bleErrNotReady: "Bluetooth の準備ができていません",
    .bleErrTurnOnFmt: "%@ に接続するには Bluetooth をオンにしてください",
    .bleErrTurnedOff: "Bluetooth がオフになりました",
    .bleErrUnableConnect: "接続できません",
    .bleErrDisconnected: "切断されました",
    .bleErrServiceMissing: "MiniFile BLE サービスが見つかりません",
    .bleErrCharsIncomplete: "BLE キャラクタリスティックが不完全です",
    .bleErrL2capUnavailable: "L2CAP チャネルを利用できません",
    .bleErrUnexpectedHandshakeFmt: "%@ から予期しないハンドシェイク応答がありました",
    .bleErrUnexpectedHotspotFmt: "%@ から予期しないホットスポット応答がありました",
    .bleStepConnect: "接続",
    .bleStepApproval: "承認待ち",
    .bleStepL2capOpen: "L2CAP 接続",
    .bleStepWrite: "書き込み",
    .bleStepHotspotStartup: "ホットスポット起動",
    .bleBannerPoweredOff: "近くの Android ホットスポット端末を自動検出するには Bluetooth をオンにしてください。",
    .bleBannerUnauthorized: "Bluetooth アクセスがオフです — 「設定」で Bluetooth を許可して近くのデバイスを検出してください。",
    .blePhaseConnectingFmt: "Bluetooth で %@ に接続中…",
    .blePhaseWaitingAcceptFmt: "%@ の承認を待っています…",
    .blePhaseFallbackHotspotFmt: "Bluetooth 接続不可 — %@ でホットスポットを開始中…",
    .blePhaseStartingHotspotFmt: "%@ でホットスポットを開始中…",
    .bleOfferTitleFmt: "%@ が %d ファイルを送信しようとしています",
    .bleOfferSubtitleFmt: "%@ · Bluetooth / Wi-Fi 経由 — QR・パスワード不要",
    .bleOfferExpiresFmt: "残り %d 秒",
    .hotspotJoinTitle: "ホットスポットに参加",
    .hotspotJoinWifiFmt: "Wi-Fi「%@」に参加",
    .hotspotOtherPhone: "相手の端末",
    .hotspotSender: "送信元",
    .hotspotHostFallback: "ホスト",
    .hotspotSubSenderFmt: "%@ の一時ホットスポットに接続すると、転送が自動で始まります。",
    .hotspotSubReceiverCountFmt: "%3$@ から %1$d ファイル（%2$@）を受信するため接続してください。",
    .hotspotSubReceiverFmt: "%@ の一時ホットスポットに接続して Received/ にファイルを受信します。",
    .hotspotSubQr: "このホットスポットに参加してから Files に戻ると、自動でホストを検出します。",
    .hotspotNetworkSsid: "ネットワーク（SSID）",
    .hotspotPassword: "パスワード",
    .hotspotCopied: "コピー済み",
    .hotspotCopyPassword: "パスワードをコピー",
    .hotspotAutoCopiedHint:
      "パスワードは自動コピー済みです。「設定 ▸ Wi-Fi」でペーストするか、iPhone のカメラで Android の QR を読み取ると入力なしで参加できます",
    .hotspotFastestWays: "最も早い参加方法",
    .hotspotStep1Camera:
      "カメラを開き、相手の画面にある Wi-Fi QR コードを読み取ってワンタップで参加した後、Files に戻ります。",
    .hotspotStep2SettingsFmt:
      "または「設定 ▸ Wi-Fi」を開き、%@ に参加してコピー済みのパスワードをペーストした後、Files に戻ります。",
    .hotspotWaitingWifi: "Wi-Fi 接続を待機中…",
    .hotspotWaitingWifiSub: "Files をバックグラウンドで開いたままにしておくと、参加後に自動で転送を再開します。",
    .hotspotJoinedWaitingFmt: "Wi-Fi 参加済み（%@）— %@ を待機中…",
    .hotspotJoinedConnectingFmt: "Wi-Fi 参加済み（%@）— 接続中…",
    .hotspotVerifyingLink: "MiniFile ピア接続を確認中…",
    .hotspotReadyReceiveFmt: "受信準備完了（%@）",
    .hotspotAnnouncedSubFmt: "%@ に通知しました — 受信ファイルは Received/ に保存されます。",
    .hotspotCouldntConnectYet: "まだ接続できません",
    .hotspotCopyAndSettings: "パスワードをコピーして設定を開く",
    .hotspotRetryConnection: "接続を再試行",
    .hotspotJoinedConnectNow: "Wi-Fi に参加済み — 今すぐ接続",
    .hotspotTimeoutAnnouncedFmt: "%@ に参加しましたが転送が始まりません。「接続を再試行」をタップしてください。",
    .hotspotTimeoutJoinFmt: "%@ への参加待機がタイムアウトしました。「今すぐ接続」をタップして再試行してください。",
    .hotspotDeferReturnToFiles: "Files に戻って転送を開始してください。",
    .hotspotRetryingNearby: "自動で再試行中 — 両方の端末を近くに置いてください。",
    .hotspotStillRetryingFmt: "%@ — 再試行中。",
    .hotspotStartingServerRetry: "転送サーバーを起動中 — 毎秒再試行しています。",
    .hotspotHostNotAnsweringFmt: "Wi-Fi（%@）に参加しましたが %@ がまだ応答しません — 再試行中。",
    .hotspotLookingRetry: "このホットスポット上で Files を検索中 — 再試行しています。",
    .hotspotNoHostRespondedFmt: "Wi-Fi（%@）に参加しましたが Files ホストの応答がありません — 再試行中。",
    .hotspotDirectTitle: "ホットスポットダイレクト",
    .hotspotQrWifi: "Wi-Fi QR",
    .hotspotQrFiles: "Files QR",
    .hotspotQrBrowser: "ブラウザ",
    .hotspotQrModeLabel: "QR モード",
    .hotspotActiveFmt: "ホットスポット稼働中 · %@",
    .hotspotWaitingInterface: "インターネット共有インターフェースを待機中…",
    .hotspotReachablePortFmt: "Files はポート %d で接続可能です。",
    .hotspotStartingReceiver: "Files 受信サーバーを起動中…",
    .hotspotTurnOnHint: "「設定 ▸ インターネット共有」をオンにしてください。最初のデバイスが参加するとネットワークが立ち上がります。",
    .hotspotFilesQrHint: "この iPhone のインターネット共有に参加済みの端末で、Files の「QR をスキャンして参加」から読み取ってください。",
    .hotspotBrowserQrHint: "この iPhone のインターネット共有に参加後、任意のカメラでスキャンするかブラウザで開いてください。",
    .hotspotJoinSsidFmt: "「%@」に参加",
    .hotspotGuideStep1: "1. 「設定 ▸ インターネット共有」をオンにします（Android で 5 GHz/6 GHz が見えない場合は「互換性を優先」をオン）。",
    .hotspotGuideStep2Fmt: "2. Android または iPhone のカメラでこの QR を読み取り、ワンタップで「%@」に参加します。",
    .hotspotGuideStep3: "3. 相手の端末で Files を開くと、下に自動でペアリングされます。",
    .hotspotEditInfo: "ホットスポット情報を編集",
    .hotspotSetupTitle: "Wi-Fi QR を設定",
    .hotspotSetupHint:
      "iOS ではアプリからインターネット共有のパスワードを取得できません。「設定 ▸ インターネット共有」のパスワードを一度保存すると、次回からカメラ用 Wi-Fi QR を自動生成します。",
    .hotspotSsidLabel: "ホットスポット名（SSID）",
    .hotspotSsidMatchesHint: "「設定 ▸ 一般 ▸ 情報 ▸ 名前」に対応します。",
    .hotspotWifiPasswordLabel: "Wi-Fi パスワード",
    .hotspotPasswordPlaceholder: "8〜63 文字",
    .a11yHidePassword: "パスワードを隠す",
    .a11yShowPassword: "パスワードを表示",
    .hotspotSaveShowQr: "保存して Wi-Fi QR を表示",
    .hotspotCopyUrl: "URL をコピー",
    .hotspotJoinedDevices: "参加済みデバイス",
    .hotspotJoinedEmptyIdle: "この iPhone のインターネット共有に参加したデバイスがここに表示されます。",
    .hotspotJoinedEmptyWaiting: "参加済みデバイスの Files を待機中… 相手の端末で Files を開いてください。",
    .hotspotIphoneTipTitle: "iPhone ↔ iPhone はホットスポット不要",
    .hotspotIphoneTipBody:
      "Wi-Fi と Bluetooth をオンにしておけば、ルーターがなくても Apple ピアツーピア Wi-Fi（AWDL）で近くの iPhone が自動で表示されます。",
    .hotspotScanQrInstead: "Android ホットスポットに参加しますか？ QR をスキャン",
    .qrDefaultTitle: "QR をスキャンして参加",
    .qrModeWifiHotspot: "Wi-Fi ホットスポット",
    .qrModeDeviceAddress: "デバイスアドレス",
    .a11yTorchOff: "ライトをオフ",
    .a11yTorchOn: "ライトをオン",
    .qrPreparingCamera: "カメラを準備中…",
    .qrPointAtCode: "MiniFile または Wi-Fi ホットスポットの QR コードに向けてください",
    .qrCameraOffTitle: "カメラアクセスがオフです",
    .qrCameraOffMsg: "QR コードをスキャンするには「設定」でカメラを許可するか、下の写真選択・手動入力をご利用ください。",
    .qrOpenSettings: "設定を開く",
    .qrCameraUnavailableTitle: "カメラを利用できません",
    .qrCameraUnavailableMsg: "写真から QR 画像を選ぶか、クリップボードからリンクを貼り付けるか、下に手動入力してください。",
    .qrPhotoBtn: "QR 写真",
    .qrClipboardNoText: "クリップボードにテキストがありません。",
    .qrHideManual: "手動入力を隠す",
    .qrEnterManually: "手動入力",
    .qrConnectionType: "接続タイプ",
    .qrSsidPlaceholder: "ホットスポット Wi-Fi 名（SSID）",
    .qrPasswordPlaceholder: "パスワード（公開ネットワークは空欄）",
    .qrWpa3Toggle: "WPA3-Personal (SAE)",
    .qrContinueGuide: "Wi-Fi 参加ガイドへ進む",
    .qrAddressPlaceholder: "例：172.20.10.1:8080 または http://192.168.43.1:8080",
    .qrConnectAddress: "このアドレスに接続",
    .qrCouldntLoadImage: "選択した画像を読み込めませんでした。",
    .qrNoCodeFound: "画像内に QR コードが見つかりませんでした。",
    .qrUnrecognized: "認識できない QR コードです：MiniFile リンク、WIFI: QR、または http:// アドレスを指定してください。",

    // HTTP WebUI & /browse
    .webPcCompanion: "PC コンパニオン",
    .webLock: "ロック",
    .webUploadFiles: "ファイルをアップロード",
    .webUploadFolder: "フォルダをアップロード",
    .webNewFolder: "新規フォルダ",
    .webDownloadZip: "ZIP でダウンロード",
    .webRefresh: "更新",
    .webSelectAll: "すべて選択",
    .webColName: "名前",
    .webColSize: "サイズ",
    .webColModified: "更新日時",
    .webFolderEmpty: "このフォルダは空です",
    .webFolderEmptyDrop: "このフォルダは空です — ここにファイルをドロップしてアップロード",
    .webDropPrompt: "ファイルまたはフォルダをドロップしてアップロード",
    .webUploads: "アップロード",
    .webMinimize: "最小化",
    .webEnterPin: "PIN を入力",
    .webEnterPinDesc: "iPhone の MiniFile アプリに表示されている PIN を入力してください。",
    .webUnlock: "ロック解除",
    .webErrEnterPin: "PIN を入力してください。",
    .webErrTooManyAttempts: "試行回数が多すぎます。しばらくしてから再試行してください。",
    .webErrIncorrectPin: "PIN が正しくありません。もう一度お試しください。",
    .webErrNetwork: "ネットワークエラー — MiniFile アプリは開いたままですか？",
    .webErrNetworkPhone: "ネットワークエラー — iPhone で MiniFile アプリは開いたままですか？",
    .webErrRequestFailed: "リクエストに失敗しました（HTTP {status}）",
    .webHome: "ホーム",
    .webDownloadAsZip: "ZIP としてダウンロード",
    .webDownload: "ダウンロード",
    .webActions: "操作",
    .webErrNameEmpty: "名前を入力してください。",
    .webErrNameInvalid: "名前に無効な文字が含まれています。",
    .webRenamedTo: "「{name}」に名前を変更しました",
    .webDeleteTitle: "{label} を削除しますか？",
    .webDeleteConfirmSingle: "選択した項目を iPhone から完全に削除します。この操作は取り消せません。",
    .webDeleteConfirmMulti: "選択した項目を iPhone から完全に削除します。この操作は取り消せません。",
    .webDeletedOne: "{n} 項目を削除しました",
    .webDeletedMany: "{n} 項目を削除しました",
    .webFolderCreated: "フォルダを作成しました",
    .webItemsCount: "{n} 項目",
    .webErrReadOnly: "このデバイスは読み取り専用です。",
    .webNetworkErrorShort: "ネットワークエラー",
    .webUploadedOne: "{n} ファイルをアップロードしました",
    .webUploadedMany: "{n} ファイルをアップロードしました",
    .webFailedSuffix: "、{n} 件失敗",
    .webUploadingProgress: "{cur}/{total} 件目をアップロード中 · {pct}% · {loaded} / {size}",
    .webUploadedSummary: "{done}/{total} 件アップロード完了",
    .webWaiting: "待機中",
    .webCanceled: "キャンセル済み",
    .webFailedPrefix: "失敗：",
    .webDropToPrefix: "送信先：",
    .webErrDropRead: "ドロップした項目を読み取れませんでした：",
    .webBrowseDownloadFolder: "フォルダをダウンロード (.zip)",
    .webBrowseFullUi: "完全な Web UI",
    .webBrowseParentFolder: "親フォルダ",
    .webBrowseDownloadLink: "ダウンロード",
    .webErrAlreadyExists: "同じ名前のファイルまたはフォルダがすでに存在します。",
    .webErrAccessDenied: "アクセスが拒否されました。",
    .webErrNotAFolder: "指定したパスはフォルダではありません。",
    .webErrNoSpace: "空き容量が不足しています。",
    .webErrNoFiles: "アップロードするファイルが見つかりません。",
    .webErrNotFound: "項目が見つかりません。",
    .webErrNotEmpty: "フォルダが空ではありません。",
    .webErrTooLarge: "ファイルまたはリクエストが大きすぎます。",
    .netErrClosed: "接続が閉じられました",
    .netErrTimeout: "接続がタイムアウトしました",
    .netErrLineTooLong: "プロトコル行が長すぎます",
    .netErrConnectFailedFmt: "接続に失敗しました：%@",
    .netErrLocalNetworkDenied:
      "「ファイル」のローカルネットワークへのアクセスがオフです。「設定 > プライバシーとセキュリティ > ローカルネットワーク」でオンにしてから再試行してください。",
    .ftpErrTlsRequiredFmt:
      "この FTP サーバーは暗号化された FTPS（FTP over TLS）接続のみを受け付けますが、「ファイル」はまだ対応していません。サーバーで通常の FTP を許可してから再試行してください。（%@）",
    .ftpErrSshPort: "このアドレスは FTP ではなく SSH / SFTP サーバーです。サーバーの FTP ポート（通常 21）を使用してください。",
    .a11yQrCode: "QR コード",
    .qrUnavailable: "QR コードを利用できません",
    .hotspotAndroidFallback: "Android ホットスポット",

    // Photos / Gallery / Media Editors
    .galleryPhotos: "写真",
    .gallerySeeAll: "すべて表示",
    .galleryHomeSubtitleNotDetermined: "写真ライブラリを閲覧・送信・編集",
    .galleryHomeSubtitleLimitedFmt: "制限付きアクセス · %d 項目",
    .galleryHomeSubtitleCountFmt: "%d 項目",
    .galleryHomeSubtitleDenied: "写真アクセスがオフ · タップして選択",
    .galleryEmptyTitle: "写真やビデオがありません",
    .galleryEmptyMsg: "ライブラリの写真やビデオがここに表示されます。",
    .galleryFilterAll: "すべて",
    .galleryFilterPhotos: "写真",
    .galleryFilterVideos: "ビデオ",
    .galleryGroupBy: "グループ化",
    .galleryGroupDay: "日別",
    .galleryGroupMonth: "月別",
    .galleryGroupYear: "年別",
    .galleryGroupPlace: "場所",
    .galleryGroupAlbum: "アルバム",
    .galleryDensityTitle: "グリッドサイズ",
    .galleryDensityLarge: "大",
    .galleryDensityMedium: "中",
    .galleryDensitySmall: "小",
    .galleryVideoSortRecent: "最新",
    .galleryVideoSortLargest: "サイズ順",
    .galleryVideoSortLongest: "再生時間順",
    .galleryToday: "今日",
    .galleryYesterday: "昨日",
    .galleryNoLocation: "位置情報なし",
    .galleryNearCoordsFmt: "%@ 付近",
    .gallerySeeAllCountFmt: "すべて表示 (%d)",
    .galleryRenamePlace: "場所の名前を変更",
    .galleryPlaceNamePlaceholder: "場所名",
    .galleryPermTitle: "写真へのアクセス",
    .galleryPermBody:
      "日付や場所で写真ライブラリを閲覧し、近くのデバイスへオリジナルを直接送信したり、簡単な編集を行えます。",
    .galleryPermContinue: "続ける",
    .galleryPermPickInstead: "写真を選んで使用",
    .galleryPermDeniedTitle: "写真へのアクセスがオフです",
    .galleryPermDeniedBody:
      "ライブラリを閲覧するには設定で写真へのアクセスを許可するか、フルアクセスなしで個別の写真を選択してください。",
    .galleryPermOpenSettings: "設定を開く",
    .galleryPermPickPhotos: "写真を選択…",
    .galleryLimitedBannerFmt: "制限付きアクセス · %d 項目",
    .galleryManage: "管理",
    .gallerySelectMorePhotos: "さらに写真を選択…",
    .galleryAllowFullAccess: "フルアクセスを許可",
    .galleryEdit: "編集",
    .gallerySaveToPhotos: "写真に保存",
    .galleryImportFromPhotos: "写真から読み込む",
    .gallerySendSourceTitleFmt: "%@ に送信",
    .gallerySendSourceFiles: "ファイル",
    .gallerySendSourceFilesSub: "ファイルから書類やフォルダを選択",
    .gallerySendSourcePhotos: "写真",
    .gallerySendSourcePhotosSub: "フルアクセスなしで写真やビデオを選択",
    .galleryExportOptionsTitle: "書き出しオプション",
    .galleryFormatOriginal: "オリジナル",
    .galleryFormatCompatible: "互換性優先",
    .galleryFormatOriginalSub: "HEIC / MOV のオリジナル画質を維持",
    .galleryFormatCompatibleSub: "JPEG / H.264 MP4 に変換",
    .galleryLocationKept: "位置情報を保持",
    .galleryLocationRemoved: "位置情報を削除",
    .galleryRemoveLocation: "位置情報を削除",
    .galleryIncludeLiveVideo: "Live Photos のビデオを含める",
    .galleryPreparingItemsFmt: "%d 項目を準備中",
    .galleryDownloadingCloudFmt: "iCloud からダウンロード中 %d / %d",
    .galleryKeepFilesOpen: "準備中は Files を開いたままにしてください",
    .gallerySavedToPhotosFmt: "%d 項目を写真に保存しました",
    .galleryOnlyMediaCanSave: "写真とビデオのみ写真アプリに保存できます",
    .galleryNotEnoughSpaceFmt: "空き容量が不足しています（必要 %@、空き %@）",
    .galleryDestPhotosSub: "写真とビデオをシステムの写真に保存",
    .galleryItemUnavailable: "この項目は利用できなくなりました",
    .galleryCloudOffline: "iCloud からダウンロードできませんでした。接続を確認してください。",
    .galleryDetailsResolution: "解像度",
    .galleryDetailsDuration: "再生時間",
    .galleryDetailsLocation: "場所",
    .galleryDetailsCaptured: "撮影日時",
    .galleryEditSaveCopy: "コピーを保存",
    .galleryEditSaveOverwrite: "保存",
    .galleryEditSaveOverwriteSub: "iOS の写真アプリで元に戻せます",
    .galleryEditLivePhotoNotice:
      "Live Photos の編集を保存すると静止画のみになり、Live 再生がオフになります。",
    .galleryEditRotate: "回転",
    .galleryEditFlip: "反転",
    .galleryEditCrop: "切り抜き",
    .galleryEditTrim: "トリム",
    .galleryEditCut: "中抜き",
    .galleryEditClearCut: "中抜きを解除",
    .galleryEditMute: "消音",
    .galleryEditUnmute: "音声あり",
    .galleryEditAspectFree: "フリー",
    .galleryEditAspectOriginal: "オリジナル",
    .galleryEditActualCutFmt: "実際のカット：%@ – %@（キーフレーム調整済み）",
    .galleryEditKeyframesAligned: "キーフレーム調整済み · ロスレス",
    .galleryEditCropReencodeNote: "画面の切り抜きは再エンコードされます",
    .galleryEditClipTooShort: "クリップが短すぎるためロスレストリムできません",
    .galleryEditVideoUnsupported: "このビデオ形式は編集できません",
    .galleryEditDiscardTitle: "編集を破棄しますか？",
    .galleryEditDiscardMsg: "保存されていない変更は失われます。",
    .galleryEditSavedCopy: "編集コピーを保存しました",
    .galleryEditSaved: "編集を保存しました",
    .galleryEditFailedFmt: "編集を保存できませんでした：%@",
    .settingsPhotosHeader: "写真",
    .settingsPhotosShowOnHome: "ホームに写真を表示",
    .settingsPhotosDefaultGroup: "デフォルトのグループ化",
    .settingsPhotosExportFormat: "書き出し形式",
    .settingsPhotosRemoveLocation: "書き出し時に位置情報を削除",
    .settingsPhotosIncludeLiveVideo: "Live Photos のビデオを含める",
    .settingsPhotosOnlinePlaces: "オンライン地名解決を使用",
    .settingsPhotosOnlinePlacesSub:
      "地区名を取得するため丸めた位置情報（約 1 km）を Apple に送信します",
    .settingsPhotosOfflineHint:
      "場所のグループ化はデフォルトでオフライン都市カタログを使用します。上の設定を有効にしない限り通信は行いません。",
    .galleryErrNoItemsSelected: "項目が選択されていません",
    .galleryErrDecodeFailed: "画像をデコードできませんでした",
    .galleryErrEncodeFailed: "編集した画像を書き出せませんでした",
    .galleryErrVideoExportUnavailable: "このデバイスではビデオを書き出せません",
    .galleryErrVideoExportFailed: "ビデオの書き出しが完了しませんでした",
    .galleryErrNoEditsToApply: "保存する変更がありません",
    .galleryEditKeyframesUnavailable: "ロスレスカット用のキーフレームを検出できませんでした",

    // iCloud Server
    .serverICloudTitle: "iCloud",
    .serverICloudSubtitle: "Drive と写真",
    .modalAddServerICloudSub: "iCloud Drive と iCloud 写真",
    .icloudSignInTitle: "iCloud にサインイン",
    .icloudReauthTitle: "iCloud に再サインイン",
    .icloudAccountNamePlaceholder: "アカウント名（任意）",
    .icloudAppleId: "Apple ID",
    .icloudPassword: "パスワード",
    .icloudPasswordNotSaved: "パスワードはこのデバイスに保存されません。",
    .icloudRegion: "地域",
    .icloudRegionAuto: "自動",
    .icloudRegionGlobal: "グローバル",
    .icloudRegionChina: "中国本土",
    .icloudSigningIn: "iCloud にサインイン中…",
    .icloudContinue: "続ける",
    .icloud2faTitle: "2ファクタ認証",
    .icloud2faPushHint: "信頼できる Apple デバイスに表示された 6 桁の確認コードを入力してください。",
    .icloud2faChinaSwitchHint:
      "このアカウントは中国本土の iCloud を使用しています。サインインを完了するため新しい確認コードを入力してください。",
    .icloud2faSmsHintFmt: "%@ に送信された 6 桁のコードを入力してください。",
    .icloud2faCode: "確認コード",
    .icloudVerify: "確認",
    .icloudResendPush: "Apple デバイスに再送信",
    .icloudUseSms: "代わりに SMS で受け取る",
    .icloudSelectPhone: "信頼できる電話番号を選択",
    .icloudAdpTitle: "Apple デバイスで承認",
    .icloudAdpDesc:
      "高度なデータ保護が有効です。信頼できる Apple デバイスで Web アクセスを承認し、「Web で iCloud データにアクセス」がオンになっていることを確認してください。",
    .icloudApprovePcsAction: "アクセスを承認",
    .icloudWebAccessDisabled:
      "Web アクセスが無効です。Apple デバイスの iCloud 設定で「Web で iCloud データにアクセス」をオンにしてください。",
    .icloudFido2Unsupported: "ハードウェアセキュリティキーを使用するアカウントにはまだ対応していません。",
    .icloudInvalidCredentials: "Apple ID またはパスワードが正しくありません。",
    .icloudInvalid2faCode: "確認コードが正しくありません。もう一度お試しください。",
    .icloudSessionExpired: "iCloud のセッション期限が切れました。再サインインしてください",
    .icloudPhotosReadOnly: "iCloud 写真は読み取り専用です",
    .icloudRootReadOnly: "ファイルを作成・アップロードするには iCloud Drive を開いてください",
    .icloudEmptyFileUnsupported: "iCloud Drive は空のファイルに対応していません。",
    .icloudUntrustedHost: "信頼できないホストへの接続をブロックしました。",
    .icloudSharedAlbumsLoadFailed: "共有アルバムを読み込めませんでした",
    .icloudSharedAlbumsLoadFailedMsg: "「再試行」をタップして共有アルバムを再読み込みしてください。",
    .toastAddedICloudFmt: "%@ を追加しました",
    .toastSignedInICloudFmt: "%@ にサインインしました",
    .modalRemoveICloudTitle: "iCloud アカウントを削除しますか？",
    .modalRemoveICloudMessage: "このデバイスから iCloud サーバーと保存済みセッションを削除します。iCloud 上のファイルには影響しません。",
    .deleteBodyICloud: "iCloud Drive の項目は「最近削除した項目」に移動されます。",
    .icloudReauthAction: "再認証",
    .icloudServiceUnavailable: "iCloud サービスは一時的に利用できません。しばらくしてから再試行してください。",
    .icloudRequestFailedFmt: "iCloud リクエストに失敗しました（HTTP %d）。再試行してください。",
    .icloudUnexpectedResponse: "iCloud から予期しない応答を受信しました。再試行してください。",
    .icloudUploadDiskSpaceFmt: "アップロードを準備するための空き容量が不足しています（%@）。",
    .icloudPcsApprovedFmt: "%@ の iCloud アクセスを承認しました",
  ]
}
