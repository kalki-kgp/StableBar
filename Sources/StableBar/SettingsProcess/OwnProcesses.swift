import Foundation
import os

/// The other half of StableBar: the Settings the bar opened, or in Settings, the bar.
private let otherHalf = OSAllocatedUnfairLock<pid_t?>(initialState: nil)

func setOtherHalf(_ pid: pid_t?) { otherHalf.withLock { $0 = pid } }

/// Whether `pid` is StableBar: this process, or the one Settings or the bar runs in. The bar treats Settings' window as
/// its own, such as when it follows the app in front or moves windows clear of itself.
func isOwnProcess(_ pid: pid_t?) -> Bool {
    guard let pid else { return false }
    return pid == getpid() || pid == otherHalf.withLock { $0 }
}
