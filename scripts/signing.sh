# Shared by local packaging and the signing runner. The caller uses set -euo pipefail.
team=43JD98Y785
signing_error() { echo "error: $*" >&2; exit 1; }

# Use only valid identities, by fingerprint. A common name alone can select an expired
# certificate or one for a different team. On CI only the temporary keychain is searched.
developer_identity() {
  local requested="$1" identities matches
  if [[ -n "$requested" && ! "$requested" =~ ^[0-9a-fA-F]{40}$ ]]; then
    signing_error "Expected a 40-digit Developer ID Application fingerprint."
  fi
  identities="$(security find-identity -v -p codesigning ${ROLLTOP_KEYCHAIN:+"$ROLLTOP_KEYCHAIN"})" ||
    signing_error "Can't list valid code signing identities."
  matches="$(awk -v team="$team" -v wanted="$requested" '
    $1 ~ /^[0-9]+\)$/ && length($2)==40 && $2 ~ /^[0-9a-fA-F]+$/ &&
    $0 ~ ("\"Developer ID Application: .* \\(" team "\\)\"$") &&
    (length(wanted)==0 || toupper($2)==toupper(wanted)) {print toupper($2)}
  ' <<< "$identities" | sort -u)"
  [[ -n "$matches" ]] || signing_error "No matching valid Developer ID Application identity for team $team. Check security find-identity -v -p codesigning."
  [[ "$matches" != *$'\n'* ]] || signing_error "Several Developer ID Application identities for team $team. Choose one with --identity FINGERPRINT."
  echo "$matches"
}

sign_code() {
  local identity="$1" path="$2"
  if [[ "$identity" == - ]]; then
    if [[ "$path" == */Rolltop.app ]]; then
      codesign --force --sign - "$path"
    else
      codesign --force --sign - --options runtime "$path"
    fi
  else
    codesign --force --sign "$identity" --options runtime --timestamp "$path"
  fi
}

sign_sparkle() {
  local framework="$1/Contents/Frameworks/Sparkle.framework" identity="$2"
  sign_code "$identity" "$framework/Versions/B/Autoupdate"
  sign_code "$identity" "$framework/Versions/B/Updater.app"
  sign_code "$identity" "$framework"
}

verify_signature() {
  local path="$1" details
  details="$(codesign --display --verbose=4 "$path" 2>&1)" || signing_error "Can't inspect $path."
  grep -qx "TeamIdentifier=$team" <<< "$details" &&
    grep -q '^Authority=Developer ID Application: ' <<< "$details" &&
    grep -q '^Timestamp=.' <<< "$details" || signing_error "Wrong team, missing Developer ID signature or missing secure timestamp on $path."
  if [[ "$path" != *.dmg ]]; then
    grep -Eq '^CodeDirectory .*flags=.*runtime' <<< "$details" || signing_error "Missing hardened runtime on $path."
  fi
}

verify_app() {
  local app="$1" framework="$1/Contents/Frameworks/Sparkle.framework"
  codesign --verify --deep --strict "$app"
  verify_signature "$framework/Versions/B/Autoupdate"
  verify_signature "$framework/Versions/B/Updater.app"
  verify_signature "$framework"
  verify_signature "$app"
}
