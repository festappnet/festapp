#!/usr/bin/env bash
set -euo pipefail

scope_file=/etc/festapp-security-monitoring/relay-scopes
test "$(id -u)" = 0
test -f "$scope_file" && test ! -L "$scope_file"
test "$(stat -c '%u:%a' "$scope_file")" = '0:600'

mapfile -t scopes < "$scope_file"
if (( ${#scopes[@]} < 1 || ${#scopes[@]} > 50 )); then
    exit 1
fi

declare -A seen
for organization in "${scopes[@]}"; do
    [[ "$organization" =~ ^[1-9][0-9]{0,17}$ ]] && [[ ! ${seen[$organization]+configured} ]] || exit 1
    seen[$organization]=1
done

printf '%s\n' "${scopes[@]}" |
    xargs -P 4 -I '{}' /usr/bin/systemctl start --wait 'festapp-security-relay@{}.service'
