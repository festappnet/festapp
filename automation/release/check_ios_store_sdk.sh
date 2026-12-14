#!/bin/bash
set -euo pipefail

minimum_sdk=27
minimum_ios=15

if [ "$#" -eq 1 ]; then
  info="$1/Info.plist"
  sdk_name="$(/usr/libexec/PlistBuddy -c 'Print :DTSDKName' "$info")"
  [[ "$sdk_name" =~ ^iphoneos([0-9]+)(\.[0-9]+)*$ ]] || {
    echo 'The archive was not built with an iPhoneOS SDK.' >&2
    exit 1
  }
  sdk_major="${BASH_REMATCH[1]}"
  minimum_version="$(/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' "$info")"
  [[ "$minimum_version" =~ ^([0-9]+)(\.[0-9]+)*$ ]] && [ "${BASH_REMATCH[1]}" -ge "$minimum_ios" ] || {
    echo 'The archive must target iOS 15 or newer.' >&2
    exit 1
  }
elif [ "$#" -eq 0 ]; then
  sdk_version="$(xcrun --sdk iphoneos --show-sdk-version)"
  [[ "$sdk_version" =~ ^([0-9]+)(\.[0-9]+)*$ ]] || {
    echo 'Unable to identify the selected iPhoneOS SDK.' >&2
    exit 1
  }
  sdk_major="${BASH_REMATCH[1]}"
else
  echo 'Usage: check_ios_store_sdk.sh [archived-app-directory]' >&2
  exit 2
fi

if [ "$sdk_major" -lt "$minimum_sdk" ]; then
  echo "The App Store build needs iOS SDK 27 or later. Select Xcode 27 or newer with DEVELOPER_DIR." >&2
  exit 1
fi
printf 'iOS App Store SDK check passed (%s).\n' "$sdk_major"
