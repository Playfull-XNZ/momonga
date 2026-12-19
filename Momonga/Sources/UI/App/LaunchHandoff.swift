import Foundation

enum LaunchHandoff {
  static let openWindowNotification = Notification.Name("MomongaOpenWindowNotification")
  static let controlNotification = Notification.Name("MomongaControlNotification")

  static func forward(
    _ args: [String],
    post: (Notification.Name, String?, [AnyHashable: Any]?) -> Void = { name, object, info in
      DistributedNotificationCenter.default().postNotificationName(
        name, object: object, userInfo: info, deliverImmediately: true
      )
    },
    activate: () -> Void
  ) {
    if let i = args.firstIndex(of: "--menu-toggle"), i + 1 < args.count,
       UUID(uuidString: args[i + 1]) != nil {
      post(controlNotification, args[i + 1], nil)
    }
    guard !TrustedUpdate.launchesInBackground(args) else { return }
    let page = args.firstIndex(of: "--tab").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    post(openWindowNotification, nil, page.map { ["page": $0] })
    activate()
  }
}
