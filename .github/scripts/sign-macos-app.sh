#!/usr/bin/env bash

set -euo pipefail

app_path=$1
identity=$2
entitlements=$3
bundle_id=$(plutil -extract CFBundleIdentifier raw -o - "$app_path/Contents/Info.plist" 2>/dev/null) || bundle_id=
bundle_id=${bundle_id:-work.kapi.kapidesk}

sign_args=(--force --options runtime --sign "$identity")
if [[ "$identity" != "-" ]]; then
  sign_args+=(--timestamp)
fi

frameworks_path="$app_path/Contents/Frameworks"
if [[ -d "$frameworks_path" ]]; then
  while IFS= read -r -d '' code; do
    if file -b "$code" | grep -q 'Mach-O'; then
      codesign "${sign_args[@]}" "$code"
    fi
  done < <(find "$frameworks_path" -type f -print0)

  while IFS= read -r -d '' framework; do
    codesign "${sign_args[@]}" "$framework"
  done < <(find "$frameworks_path" -depth -type d -name '*.framework' -print0)
fi

server="$app_path/Contents/MacOS/kapidesk-server"
if [[ -f "$server" && ! -L "$server" ]]; then
  codesign "${sign_args[@]}" --identifier "$bundle_id" --generate-entitlement-der \
    --entitlements "$entitlements" "$server"
fi

for helper_name in service kapidesk-daemon kapidesk-agent kapidesk-tray; do
  helper_path="$app_path/Contents/MacOS/$helper_name"
  if [[ -f "$helper_path" && ! -L "$helper_path" ]]; then
    codesign "${sign_args[@]}" "$helper_path"
  fi
done

codesign "${sign_args[@]}" --generate-entitlement-der \
  --entitlements "$entitlements" "$app_path"
codesign --verify --deep --strict --verbose=2 "$app_path"

actual_entitlements=$(codesign -d --entitlements :- "$app_path" 2>/dev/null)
audio_input=$(plutil -extract 'com\.apple\.security\.device\.audio-input' raw - \
  <<<"$actual_entitlements")
if [[ "$audio_input" != "true" ]]; then
  echo "Missing com.apple.security.device.audio-input entitlement" >&2
  exit 1
fi
