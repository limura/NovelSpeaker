#!/bin/sh
set -eu
cd "$(dirname "$0")"

# Source patches only. Large library builds and vendor copies are explicit commands.
if [ "${1-}" = "--audio-sources" ]; then
    shift
    exec python3 -B scripts/audio_library_patches.py "$@"
fi

# Validate/apply Erik first so an unknown upstream version stops before other patches.
ruby scripts/patch_erik_main_thread.rb

apply_once() {
    target=$1
    diff=$2
    if patch --dry-run --batch --forward -F 0 "$target" "$diff" >/dev/null 2>&1; then
        patch --batch --forward -F 0 "$target" "$diff"
    elif patch --dry-run --batch --reverse -F 0 "$target" "$diff" >/dev/null 2>&1; then
        printf '%s\n' "already_patched: $target"
    else
        printf '%s\n' "Cannot safely apply $diff to $target" >&2
        return 1
    fi
}

ruby scripts/patch_icecream_worker_startup.rb
ruby scripts/patch_icecream_storybulk_delete.rb
ruby scripts/patch_icecream_private_receive_ack.rb
ruby scripts/patch_icecream_storybulk_transport_diagnostics.rb
ruby scripts/patch_icecream_local_asset_receive_fence.rb
apply_once Pods/IceCream/IceCream/Classes/CKRecordConvertible.swift IceCream_CKRecordConvertible.swift.patch
#(cd Pods/RATreeView/RATreeView/RATreeView/Private\ Files; patch RATreeView+Enums.m ../../../../../RATreeView_RATreeView+Enums.m.patch)
