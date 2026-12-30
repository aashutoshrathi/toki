import Foundation
import Security

enum ResetWakeInstaller {
    enum Action: String { case install, remove }

    static let helperDirectory = "/Library/PrivilegedHelperTools"
    static let owner = "local.toki.reset-wake-\(getuid())"
    static let helperPath = "\(helperDirectory)/\(owner)-v2"

    static var hasInstalledHelper: Bool {
        FileManager.default.fileExists(atPath: helperPath)
            || FileManager.default.fileExists(atPath: "\(helperDirectory)/\(owner)")
    }

    static func command(for action: Action) -> String? {
        guard Bundle.main.bundleURL.pathExtension == "app",
              getuid() != 0,
              let requirement = runningBundleRequirement() else { return nil }
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        // The elevated program is an argument from this running binary. It never
        // sources the installer, helper, or sudo policy from a writable location.
        let bootstrap = #"exec /usr/bin/env -i SUDO_UID="$SUDO_UID" /bin/bash -p -c "$@""#
        let arguments = [bootstrap, "toki-wake-env", script, "toki-wake-setup", action.rawValue,
                         Bundle.main.bundleURL.path, architecture, requirement]
        return "/usr/bin/sudo -k -- /bin/bash -p -c " + arguments.map { "'\(shellEscaped($0))'" }.joined(separator: " ")
    }

    private static func runningBundleRequirement() -> String? {
        let flags = SecCSFlags(rawValue: 0)
        var running: SecCode?
        var onDisk: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf(flags, &running) == errSecSuccess, let running,
              SecCodeCopyStaticCode(running, flags, &onDisk) == errSecSuccess, let onDisk,
              SecCodeCopySigningInformation(onDisk, flags, &information) == errSecSuccess,
              let signingInfo = information as? [String: Any],
              let hash = signingInfo[kSecCodeInfoUnique as String] as? Data, hash.count == 20 else { return nil }
        let text = "cdhash H\"\(hash.map { String(format: "%02x", $0) }.joined())\""
        var requirement: SecRequirement?
        // Signing information alone comes from disk. Dynamic validation binds
        // the requirement to the running process before it is sent to sudo.
        guard SecRequirementCreateWithString(text as CFString, flags, &requirement) == errSecSuccess,
              let requirement,
              SecCodeCheckValidity(running, flags, requirement) == errSecSuccess else { return nil }
        return text
    }

    private static let script = #"""
    set -euo pipefail
    umask 077
    export LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin:/sbin

    fail() { echo "$*" >&2; exit 1; }
    [[ $EUID -eq 0 && ${SUDO_UID:-} =~ ^[1-9][0-9]*$ ]] || fail 'Run this command from your usual macOS account.'

    owner="local.toki.reset-wake-$SUDO_UID"
    helper_dir=/Library/PrivilegedHelperTools
    policy_dir=/private/etc/sudoers.d
    legacy_helper="$helper_dir/$owner"
    legacy_policy="$policy_dir/toki-reset-wake-$SUDO_UID"
    helper="$legacy_helper-v2"
    policy="$legacy_policy-v2"

    # The verified source and both destination files must be beyond the reach
    # of the invoking user before any code or policy is trusted.
    check_directory() {
      local mode
      [[ -d "$1" && ! -L "$1" && $(/usr/bin/stat -f '%u' "$1") == 0 ]] || fail "Untrusted directory: $1"
      mode=$(/usr/bin/stat -f '%Lp' "$1")
      (( (8#$mode & 022) == 0 )) || fail "Writable directory: $1"
      [[ $(/bin/ls -lde "$1" | /usr/bin/wc -l) -eq 1 ]] || fail "Unexpected access rules: $1"
    }

    for directory in / /Library /private /private/etc /private/var /private/var/root; do
      check_directory "$directory"
    done
    stage=$(/usr/bin/mktemp -d /private/var/root/toki-wake.XXXXXXXX)
    helper_temp=
    policy_temp=
    trap '/bin/rm -rf "$stage"; if [[ -n "$helper_temp" ]]; then /bin/rm -f "$helper_temp"; fi; if [[ -n "$policy_temp" ]]; then /bin/rm -f "$policy_temp"; fi' EXIT
    bundle="$stage/Toki.app"
    /usr/bin/ditto "$2" "$bundle"
    /usr/bin/codesign --verify --strict --deep --architecture "$3" --test-requirement "=$4" "$bundle" ||
      fail 'The app on disk does not match the running Toki build.'
    source_helper="$bundle/Contents/MacOS/TokiResetWake"
    for item in "$bundle" "$bundle/Contents" "$bundle/Contents/MacOS" "$source_helper" "$bundle/Contents/Info.plist"; do
      [[ ! -L "$item" ]] || fail 'The verified bundle contains an unexpected symbolic link.'
    done
    [[ -f "$source_helper" && -x "$source_helper" ]] || fail 'The verified bundle is missing the wake helper.'
    expected=$(/usr/bin/plutil -extract TokiResetWakeSHA256 raw "$bundle/Contents/Info.plist")
    digest=$(/usr/bin/shasum -a 256 "$source_helper")
    digest=${digest%% *}
    [[ $expected =~ ^[0-9a-f]{64}$ && $digest == "$expected" ]] || fail 'The wake helper does not match the signed bundle receipt.'

    for directory in "$helper_dir" "$policy_dir"; do
      if [[ ! -e "$directory" && ! -L "$directory" && $1 == install ]]; then
        /usr/bin/install -d -o root -g wheel -m 755 "$directory"
      fi
      if [[ -e "$directory" || -L "$directory" ]]; then check_directory "$directory"; fi
    done
    for item in "$helper" "$legacy_helper" "$policy" "$legacy_policy"; do
      [[ ! -L "$item" && ( ! -e "$item" || -f "$item" ) ]] || fail "Unexpected installation path: $item"
    done

    case "$1" in
      install)
        /usr/bin/printf '#%s ALL=(root) NOPASSWD: NOSETENV: sha256:%s %s\n' "$SUDO_UID" "$digest" "$helper" > "$stage/policy"
        /usr/sbin/visudo -cqf "$stage/policy"
        helper_temp=$(/usr/bin/mktemp "$helper_dir/.toki-wake.XXXXXXXX")
        policy_temp=$(/usr/bin/mktemp "$policy_dir/.toki-wake.XXXXXXXX")
        /usr/bin/install -o root -g wheel -m 755 "$source_helper" "$helper_temp"
        /usr/bin/install -o root -g wheel -m 440 "$stage/policy" "$policy_temp"
        /bin/mv -f "$policy_temp" "$policy"
        /bin/mv -f "$helper_temp" "$helper"
        if ! /usr/bin/sudo -n -u "#$SUDO_UID" -- /usr/bin/sudo -n -k -- "$helper" check; then
          /bin/rm -f "$policy" "$helper"
          fail 'sudo did not accept the installed wake permission. The new helper was removed.'
        fi
        /bin/rm -f "$legacy_policy" "$legacy_helper"
        echo 'Toki wake helper installed. Click Check setup in Toki.'
        ;;
      remove)
        /bin/rm -f "$policy" "$legacy_policy"
        if ! "$source_helper" cancel; then
          /bin/rm -f "$helper" "$legacy_helper"
          fail 'Wake permission was removed, but cancellation failed. Check pmset -g sched.'
        fi
        /bin/rm -f "$helper" "$legacy_helper"
        echo 'Toki wake helper and its sudo permission were removed.'
        ;;
      *) fail 'Unknown wake helper action.' ;;
    esac
    """#
}
