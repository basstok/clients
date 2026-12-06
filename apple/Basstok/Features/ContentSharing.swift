import Foundation
import SwiftUI

struct CommunityShareLink: View {
    @Environment(AppState.self) private var state

    var body: some View {
        if state.connection?.account?.membershipAdmission == .invitationRequired {
            if state.canManageGroupInvitations {
                Button(localized("Invitations"), systemImage: "person.badge.plus") {
                    state.groupInvitationsScope = state.personalPresentationScope
                }.accessibilityIdentifier("manage-group-invitations")
            }
        }
        if let account = state.connection?.account,
           account.membershipAdmission == .open || account.systemLabels.isEmpty,
           let origin = state.connection?.baseURL,
           origin.scheme == "https" {
            ShareLink(item: origin) {
                SwiftUI.Label(localized("Share link"), systemImage: "square.and.arrow.up")
            }
            .accessibilityIdentifier("invite-community")
        }
    }
}


func contentShareURL(origin: URL?, publicPath: String?, commentID: String? = nil) -> URL? {
    guard let origin, origin.scheme?.lowercased() == "https",
          let canonicalOrigin = try? BasstokAPI.normalizeCommunityAddress(
              origin.absoluteString, allowLocalHTTP: false
          ),
          var destination = URLComponents(url: canonicalOrigin, resolvingAgainstBaseURL: false),
          let publicPath, publicPath.utf8.count <= 8192,
          publicPath.hasPrefix("/"), !publicPath.hasPrefix("//"),
          !publicPath.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
          let relative = URLComponents(string: publicPath),
          relative.scheme == nil, relative.host == nil,
          relative.fragment == nil, relative.path.count > 1, !relative.path.hasPrefix("//"),
          !relative.path.contains("\\"),
          !relative.path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
          !relative.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
    else { return nil }

    destination.percentEncodedPath = relative.percentEncodedPath
    destination.percentEncodedQuery = relative.percentEncodedQuery
    if let commentID {
        guard !commentID.isEmpty, commentID.utf8.count <= 256,
              !commentID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return nil }
        var query = relative.percentEncodedQueryItems ?? []
        query.removeAll { $0.name.removingPercentEncoding == "comment" }
        query.append(URLQueryItem(name: "comment", value: BasstokAPI.pathSegment(commentID)))
        destination.percentEncodedQueryItems = query
    }
    return destination.url
}
