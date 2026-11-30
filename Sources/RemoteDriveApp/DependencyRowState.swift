import Foundation
import RemoteDriveCore

/// What the row's status area shows.
enum DependencyRowStatus: Equatable {
    case installed(String)
    case upgradeNeeded(installed: String, minimum: String)
    case phase(DependencyInstallModel.Phase)
}

/// What a setup row shows for one prerequisite.
///
/// Presence — the detector's directory/executable flag — decides whether the
/// package is installed. The version string only decorates the line: a missing
/// receipt under a working install must not offer a reinstall (upstream removes
/// the previous installation first), and a stale receipt without the files
/// must not hide the button on a machine that lacks the package.
struct DependencyRowState: Equatable {
    let isPresent: Bool
    let version: String?
    var needsUpgrade = false
    var minimumVersion: String?

    var isInstalled: Bool { isPresent }

    var installedLine: String? {
        guard isPresent else { return nil }
        return version.map { localized("已安装 %@", $0) } ?? localized("已安装")
    }

    var offersInstall: Bool { !isPresent }

    /// Presence wins over the coordinator's phase. A timed-out or failed
    /// attempt stays in the coordinator after the user installs the package
    /// another way (or after `Check Again`), and the row must not keep
    /// claiming the installation did not finish.
    func status(phase: DependencyInstallModel.Phase) -> DependencyRowStatus {
        if isPresent {
            if needsUpgrade, let version, let minimumVersion {
                return .upgradeNeeded(installed: version, minimum: minimumVersion)
            }
            if let line = installedLine {
                return .installed(line)
            }
        }
        return .phase(phase)
    }
}

/// Preferences' "环境" line for one prerequisite: presence first, version as
/// the detail.
func dependencyVersionText(present: Bool, version: String?) -> String {
    guard present else { return localized("未安装") }
    return version ?? localized("版本未知")
}
