import AuthenticationServices
import Combine
import Foundation
import UIKit

/// Hosts `ASWebAuthenticationSession` for the Google Drive OAuth PKCE browser flow (pure UIKit).
@MainActor
public final class WebAuthPresenter: NSObject, ObservableObject,
  ASWebAuthenticationPresentationContextProviding
{
  private var session: ASWebAuthenticationSession?

  public override init() {
    super.init()
  }

  public func start(
    url: URL,
    scheme: String,
    completion: @escaping @Sendable (Result<URL, Error>) -> Void
  ) {
    session?.cancel()
    let s = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { callback, error in
      if let callback = callback {
        completion(.success(callback))
      } else {
        completion(.failure(error ?? DriveError.badResponse(L10n.tr(.driveSignInCancelled))))
      }
    }
    s.presentationContextProvider = self
    s.prefersEphemeralWebBrowserSession = false
    session = s
    s.start()
  }

  public func cancel() {
    session?.cancel()
    session = nil
  }

  public nonisolated func presentationAnchor(for session: ASWebAuthenticationSession)
    -> ASPresentationAnchor
  {
    MainActor.assumeIsolated {
      UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        ?? ASPresentationAnchor()
    }
  }
}
