import Foundation
import Shared

/// Restores helper bridges referenced across the Duet / Argon 3+1 navigation and task stream files.
typealias ChatSubAgentAvatarIdentity = String
typealias IOSSubAgentActivityStatus = IOSAdvancedTaskStatus
typealias IOSSubAgentActivityItem = IOSSubAgentActivity

extension IOSSubAgentActivity {
    var subtitle: String {
        statusTitle
    }
}
