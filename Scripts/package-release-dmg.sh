#!/bin/zsh
# Create a signed, notarized direct-distribution DMG with local credentials.
set -euo pipefail

project_root="${0:A:h:h}"
cd "$project_root"

local_signing_config="$project_root/Config/LocalSigning.xcconfig"
configuration="Release"
build_root="$project_root/build"
output_dir="$build_root/artifacts"
mkdir -p "$build_root"

read_xcconfig_value() {
  local key="$1"
  /usr/bin/awk -v key="$key" '
    /^[[:space:]]*\/\// { next }
    $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      sub("^[[:space:]]*" key "[[:space:]]*=[[:space:]]*", "")
      sub("[[:space:]]*(//.*)?$", "")
      print
      exit
    }
  ' "$local_signing_config"
}

require_value() {
  local key="$1"
  local value="$2"
  if [[ -z "$value" || "$value" == *'$('* || "$value" == *'${'* ]]; then
    print -u2 -- "Missing or unresolved $key in Config/LocalSigning.xcconfig."
    exit 2
  fi
}

if [[ ! -f "$local_signing_config" ]]; then
  print -u2 -- "Missing Config/LocalSigning.xcconfig. Copy Config/LocalSigning.xcconfig.example and fill the local values."
  exit 2
fi

team_id=$(read_xcconfig_value TIDYTAP_DEVELOPMENT_TEAM)
identity=$(read_xcconfig_value TIDYTAP_DEVELOPER_ID_APPLICATION)
icloud_profile=$(read_xcconfig_value TIDYTAP_CLOUDKIT_PROFILE_SPECIFIER)
require_value TIDYTAP_DEVELOPMENT_TEAM "$team_id"
require_value TIDYTAP_DEVELOPER_ID_APPLICATION "$identity"
require_value TIDYTAP_CLOUDKIT_PROFILE_SPECIFIER "$icloud_profile"

if [[ ! "$team_id" =~ '^[A-Z0-9]{10}$' ]]; then
  print -u2 -- "TIDYTAP_DEVELOPMENT_TEAM must be a 10-character Apple Team ID."
  exit 2
fi
if [[ "$identity" != "Developer ID Application:"* || "$identity" != *"($team_id)" ]]; then
  print -u2 -- "TIDYTAP_DEVELOPER_ID_APPLICATION must be a Developer ID Application identity for TIDYTAP_DEVELOPMENT_TEAM."
  exit 2
fi

if ! /usr/bin/security find-identity -v -p codesigning 2>/dev/null | /usr/bin/grep -Fq "$identity"; then
  print -u2 -- "The configured Developer ID Application identity is unavailable in this keychain."
  exit 2
fi
notary_dir=${TIDYTAP_NOTARY_CREDENTIALS_DIR:-}
if [[ -z "$notary_dir" || ! -r "$notary_dir/testflight.env" ]]; then
  print -u2 -- "Set TIDYTAP_NOTARY_CREDENTIALS_DIR to the local directory containing the App Store Connect team key and testflight.env."
  exit 2
fi
read_notary_value() {
  /usr/bin/awk -v key="$1" '
    $0 ~ "^[[:space:]]*(export[[:space:]]+)?" key "=" {
      sub(/^[^=]*=/, "")
      gsub(/^[[:space:]"\047]+|[[:space:]"\047]+$/, "")
      print
      exit
    }
  ' "$notary_dir/testflight.env"
}
notary_key_id=$(read_notary_value ASC_KEY_ID)
notary_issuer_id=$(read_notary_value ASC_ISSUER_ID)
notary_key="$notary_dir/AuthKey_$notary_key_id.p8"
if [[ ! "$notary_key_id" =~ '^[A-Z0-9]{10}$' || ! "$notary_issuer_id" =~ '^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$' || ! -r "$notary_key" ]]; then
  print -u2 -- "The local App Store Connect team key or its identifiers are missing or invalid."
  exit 2
fi
notary_credentials=(--key "$notary_key" --key-id "$notary_key_id" --issuer "$notary_issuer_id")
if ! /usr/bin/xcrun notarytool history "${notary_credentials[@]}" >/dev/null 2>&1; then
  print -u2 -- "Apple notarization could not authenticate the App Store Connect team key."
  exit 2
fi

candidate_dir=$(mktemp -d "$build_root/.release-candidate.XXXXXX")
step_number=0
publication_lock=""

cleanup() {
  if [[ -n "$publication_lock" && -d "$publication_lock" ]]; then
    rmdir "$publication_lock"
  fi
  rm -rf "$candidate_dir"
}
trap cleanup EXIT

print_sanitized_log() {
  local log_path="$1"
  TIDYTAP_PROJECT_ROOT="$project_root" \
    TIDYTAP_IDENTITY="$identity" \
    TIDYTAP_TEAM_ID="$team_id" \
    TIDYTAP_NOTARY_KEY="$notary_key" \
    TIDYTAP_NOTARY_KEY_ID="$notary_key_id" \
    TIDYTAP_NOTARY_ISSUER_ID="$notary_issuer_id" \
    /usr/bin/perl -ne '
      BEGIN {
        $root = $ENV{TIDYTAP_PROJECT_ROOT};
        $identity = $ENV{TIDYTAP_IDENTITY};
        $team = $ENV{TIDYTAP_TEAM_ID};
        $count = 0;
      }
      s/\Q$root\E/<project>/g;
      s/\Q$identity\E/<signing-identity>/g;
      s/\Q$team\E/<team-id>/g;
      for $name (qw(TIDYTAP_NOTARY_KEY TIDYTAP_NOTARY_KEY_ID TIDYTAP_NOTARY_ISSUER_ID)) {
        $value = $ENV{$name};
        s/\Q$value\E/<notary-credential>/g;
      }
      s{/(?:Users|private/var/folders|var/folders)/[^\s:]+}{<local-path>}g;
      s/[\r\n]+//g;
      $_ = substr($_, 0, 400) . "...\n" if length($_) > 400;
      print;
      last if ++$count >= 25;
    ' "$log_path"
}

run_step() {
  local label="$1"
  local hint="$2"
  shift 2
  ((step_number += 1))
  local log_path="$candidate_dir/step-$step_number.log"

  if ! "$@" >"$log_path" 2>&1; then
    print -u2 -- "$label failed. $hint"
    print_sanitized_log "$log_path" >&2
    exit 1
  fi
}

run_step \
  "Release signing settings verification" \
  "Check the ignored local signing configuration." \
  "$project_root/Scripts/verify-release-build-settings.sh" --require-local

archive_path="$candidate_dir/TidyTap.xcarchive"
run_step \
  "Release archive" \
  "Check the Release build settings and source errors." \
  xcodebuild \
    -quiet \
    -project TidyTap.xcodeproj \
    -scheme TidyTap \
    -configuration "$configuration" \
    -archivePath "$archive_path" \
    archive

export_options="$candidate_dir/ExportOptions.plist"
app_identifier=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \
  "$archive_path/Products/Applications/TidyTap.app/Contents/Info.plist")
/usr/bin/python3 - "$export_options" "$team_id" "$identity" "$app_identifier" "$icloud_profile" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "wb") as output:
    plistlib.dump({
        "method": "developer-id",
        "destination": "export",
        "signingStyle": "manual",
        "teamID": sys.argv[2],
        "signingCertificate": sys.argv[3],
        "provisioningProfiles": {sys.argv[4]: sys.argv[5]},
    }, output)
PY
export_path="$candidate_dir/export"
run_step \
  "Release Developer ID export" \
  "Xcode must re-sign Sparkle's nested updater services for distribution." \
  xcodebuild \
    -quiet \
    -exportArchive \
    -archivePath "$archive_path" \
    -exportPath "$export_path" \
    -exportOptionsPlist "$export_options"

app_path="$export_path/TidyTap.app"
helper_path="$app_path/Contents/MacOS/TidyTapHelper"
if [[ ! -d "$app_path" || ! -x "$helper_path" ]]; then
  print -u2 -- "Release archive did not contain TidyTap.app with its embedded TidyTapHelper executable."
  exit 1
fi

verify_developer_id_signature() {
  local artifact_path="$1"
  local artifact_label="$2"
  local signature_details

  run_step \
    "$artifact_label signature verification" \
    "Check that the artifact was signed by the configured Developer ID." \
    /usr/bin/codesign --verify --strict --verbose=2 "$artifact_path"
  signature_details=$(/usr/bin/codesign -dvv "$artifact_path" 2>&1)
  if ! /usr/bin/grep -Fqx "Authority=$identity" <<<"$signature_details" || \
    ! /usr/bin/grep -Fqx "TeamIdentifier=$team_id" <<<"$signature_details"; then
    print -u2 -- "$artifact_label was not signed by the configured Developer ID team."
    exit 1
  fi
}

# Verify both independently. --deep alone can hide an incorrectly signed helper.
verify_developer_id_signature "$helper_path" "Release helper"
verify_developer_id_signature "$app_path" "Release app"
sparkle_framework="$app_path/Contents/Frameworks/Sparkle.framework"
if [[ ! -d "$sparkle_framework" ]]; then
  print -u2 -- "Release app is missing Sparkle.framework."
  exit 1
fi
verify_developer_id_signature "$sparkle_framework" "Release Sparkle framework"
for component in \
  "$sparkle_framework/Versions/B/Autoupdate" \
  "$sparkle_framework/Versions/B/Updater.app" \
  "$sparkle_framework/Versions/B/XPCServices/Downloader.xpc" \
  "$sparkle_framework/Versions/B/XPCServices/Installer.xpc"; do
  verify_developer_id_signature "$component" "Release Sparkle component"
done
run_step \
  "Release app nested-code verification" \
  "Check Developer ID signing of Sparkle's bundled services." \
  /usr/bin/codesign --verify --deep --strict --verbose=2 "$app_path"
run_step \
  "Release CloudKit configuration verification" \
  "Configure the matching container, app entitlement and Developer ID provisioning profile." \
  /usr/bin/python3 "$project_root/Scripts/verify-clipboard-cloudkit-configuration.py" "$app_path" --require-cloudkit

version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app_path/Contents/Info.plist")
if [[ -z "$version" ]]; then
  print -u2 -- "Could not determine the app version."
  exit 1
fi

dmg_name="TidyTap-$version.dmg"
candidate_dmg="$candidate_dir/$dmg_name"
run_step \
  "Release DMG creation" \
  "Check the build-only Python environment, committed installer background, and archived app bundle." \
  "$project_root/Scripts/create-installer-dmg.sh" \
    --source-directory "$project_root" \
    --app "$app_path" \
    --volume-name "TidyTap" \
    --output "$candidate_dmg"

# Gatekeeper assesses the disk-image container itself. Sign it before it is
# submitted so Apple's ticket binds to the Developer ID-signed DMG.
run_step \
  "Release DMG signing" \
  "Check that the configured Developer ID identity can sign disk images." \
  /usr/bin/codesign --force --sign "$identity" --timestamp "$candidate_dmg"
verify_developer_id_signature "$candidate_dmg" "Release DMG"

release_dmg_signature_details=$(/usr/bin/codesign -dvv "$candidate_dmg" 2>&1)
if ! /usr/bin/grep -Eq '^Timestamp=.+$' <<<"$release_dmg_signature_details"; then
  print -u2 -- "Release DMG is missing a secure signing timestamp."
  exit 1
fi

run_step \
  "Notarization submission" \
  "Check Apple notarization service availability and the App Store Connect team key." \
  /usr/bin/xcrun notarytool submit "$candidate_dmg" "${notary_credentials[@]}" --wait --output-format json
notary_status=$(/usr/bin/plutil -extract status raw "$candidate_dir/step-$step_number.log")
if [[ "$notary_status" != Accepted ]]; then
  print -u2 -- "Apple notarization did not accept the release DMG: $notary_status."
  exit 1
fi
run_step \
  "Notarization stapling" \
  "Apple accepted the candidate, but its ticket could not be attached." \
  /usr/bin/xcrun stapler staple "$candidate_dmg"
run_step \
  "Stapled ticket validation" \
  "The attached notarization ticket did not validate." \
  /usr/bin/xcrun stapler validate "$candidate_dmg"
run_step \
  "Gatekeeper assessment" \
  "The notarized candidate was not accepted by Gatekeeper." \
  /usr/sbin/spctl --assess --type open --context context:primary-signature -vv "$candidate_dmg"

candidate_sidecar="$candidate_dmg.sha256"
(
  cd "$candidate_dir"
  /usr/bin/shasum -a 256 "$dmg_name" > "${dmg_name}.sha256"
)
run_step \
  "Release checksum verification" \
  "The candidate DMG changed while it was being packaged." \
  "$project_root/Scripts/verify-dmg-sidecar.sh" "$candidate_dmg"

mkdir -p "$output_dir"
final_dir="$output_dir/${dmg_name:r}"
publication_lock="$output_dir/.${dmg_name:r}.lock"
if ! mkdir "$publication_lock"; then
  print -u2 -- "Another package operation is already preparing this version."
  exit 1
fi
if [[ -e "$final_dir" || -L "$final_dir" ]]; then
  print -u2 -- "A release package for this version already exists; it was left unchanged."
  exit 1
fi

publication_dir="$candidate_dir/publication"
mkdir "$publication_dir"
mv "$candidate_dmg" "$publication_dir/$dmg_name"
mv "$candidate_sidecar" "$publication_dir/${dmg_name}.sha256"
# This same-filesystem directory rename exposes the DMG and sidecar together.
mv "$publication_dir" "$final_dir"
rmdir "$publication_lock"
publication_lock=""

relative_dmg="build/artifacts/${dmg_name:r}/$dmg_name"
checksum=$(cut -d ' ' -f 1 "$final_dir/${dmg_name}.sha256")
print -- "Created notarized Release DMG: $relative_dmg"
print -- "SHA-256: $checksum"
