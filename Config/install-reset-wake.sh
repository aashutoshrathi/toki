#!/bin/bash
set -euo pipefail

uid=$(/usr/bin/id -u)
if [[ "$uid" == 0 || $# -gt 1 || ( $# == 1 && "${1:-}" != --uninstall ) ]]; then
  echo 'Run this script as your usual macOS user. The only option is --uninstall.' >&2
  exit 1
fi

name="local.toki.reset-wake-$uid"
helper_dir=/Library/PrivilegedHelperTools
policy_dir=/private/etc/sudoers.d
helper="$helper_dir/$name"
policy="$policy_dir/toki-reset-wake-$uid"

if [[ "${1:-}" == --uninstall ]]; then
  cancel_status=0
  if [[ -x "$helper" ]]; then
    /usr/bin/sudo -- "$helper" cancel || cancel_status=$?
    if [[ "$cancel_status" -ne 0 ]]; then
      echo 'Warning: could not cancel any scheduled Toki wake event; check pmset -g sched.' >&2
    fi
  fi
  /usr/bin/sudo /bin/rm -f "$policy" "$helper"
  exit "$cancel_status"
fi

bundle_contents="$(cd "$(/usr/bin/dirname "$0")/.." && pwd)"
source_helper="$bundle_contents/MacOS/TokiResetWake"
if [[ ! -x "$source_helper" ]]; then
  echo 'Run the copy of this script inside a built Toki.app.' >&2
  exit 1
fi

temp_dir=$(/usr/bin/mktemp -d)
trap '/bin/rm -rf "$temp_dir"' EXIT
# Only this user can run this fixed, root-owned executable without a password.
/usr/bin/printf '#%s ALL=(root) NOPASSWD: NOSETENV: %s\n' "$uid" "$helper" > "$temp_dir/policy"
/usr/sbin/visudo -cqf "$temp_dir/policy"

for directory in "$helper_dir" "$policy_dir"; do
  if [[ ! -d "$directory" ]]; then /usr/bin/sudo /usr/bin/install -d -o root -g wheel -m 755 "$directory"; fi
done
# Stage replacements under filenames ignored by sudoers, then rename them into place.
suffix=".${temp_dir##*/}"
/usr/bin/sudo /usr/bin/install -o root -g wheel -m 755 "$source_helper" "$helper$suffix"
/usr/bin/sudo /bin/mv -f "$helper$suffix" "$helper"
/usr/bin/sudo /usr/bin/install -o root -g wheel -m 440 "$temp_dir/policy" "$policy$suffix"
/usr/bin/sudo /bin/mv -f "$policy$suffix" "$policy"
/usr/bin/sudo -n -k -- "$helper" check
echo 'Toki wake helper installed. Click Check setup in Toki.'
