# Stand-ins for the sign-in question. Source after tests/lib.sh.
# Put the sign-in response before a stand-in's build behavior.
agy_test_status() {
  local file="$1"
  sed '1a\
[ "${1:-} ${2:-}" != "login --status" ] || exit 0
' "$file" > "$file.auth"
  cat "$file.auth" > "$file"
  if [ "${2:-}" = build ] || [ "${2:-}" = build-quota ]; then
    sed '1a\
[ "${1:-}" != models ] || exit 0
' "$file" > "$file.auth"
    cat "$file.auth" > "$file"
  fi
  if [ "${2:-}" = build ]; then
    sed '1a\
[ "${!#}" != /quota ] || exit 1
' "$file" > "$file.auth"
    cat "$file.auth" > "$file"
  fi
  rm "$file.auth"
}
# agy_test_signin DIR in|out|unknown — a stand-in agy that only answers `login --status`, with agy 1.6's words.
agy_test_signin() {
  mkdir -p "$1"
  case "$2" in
    in) printf '#!/bin/bash\n[ "$1 $2" = "login --status" ] || exit 9\necho "Signed in as you@example.com (Google OAuth)."\n' ;;
    out) printf '#!/bin/bash\n[ "$1 $2" = "login --status" ] || exit 9\necho "Error: not signed in; run agy login to sign in" >&2; exit 1\n' ;;
    *) printf '#!/bin/bash\necho "Error: could not verify saved credentials: offline" >&2; exit 1\n' ;;
  esac > "$1/agy"
  chmod +x "$1/agy"
}
