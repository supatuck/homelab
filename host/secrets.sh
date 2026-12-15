#!/bin/bash
# Encrypted copies of the secret files, so they can live in git.
# The plaintext files stay where the stack reads them (mode 600, untracked);
# secrets/ holds one SOPS-encrypted copy of each (values encrypted to the age
# key in ~/.config/sops/age/keys.txt; each file is encrypted whole, so a
# decrypt gives back the exact bytes).
#   host/secrets.sh encrypt        after editing any plaintext file: refresh
#                                  the encrypted copies, then commit secrets/
#   host/secrets.sh decrypt        write the plaintext files from secrets/
#                                  (new machine or restore; refuses to
#                                  overwrite unless --force)
#   host/secrets.sh status         which plaintext files differ from secrets/
set -euo pipefail
cd "$(dirname "$0")/.."
# plaintext path : encrypted name : format
FILES="
.env:env.enc:binary
dispatcharr/secrets.env:dispatcharr.secrets.env.enc:binary
jellystat/secrets.env:jellystat.secrets.env.enc:binary
audiobookrequest/secrets.env:audiobookrequest.secrets.env.enc:binary
immich/secrets.env:immich.secrets.env.enc:binary
authentik/secrets.env:authentik.secrets.env.enc:binary
configarr/config/secrets.yml:configarr.secrets.yml.enc:binary
"
cmd=${1:-status}; force=${2:-}
for row in $FILES; do
  IFS=: read -r plain enc fmt <<<"$row"
  case $cmd in
    encrypt)
      [ -f "$plain" ] || { echo "skip (missing): $plain"; continue; }
      if [ -f "secrets/$enc" ] && sops decrypt --input-type "$fmt" --output-type "$fmt" "secrets/$enc" 2>/dev/null | cmp -s - "$plain"; then
        echo "unchanged: $plain"; continue
      fi
      sops encrypt --filename-override "secrets/$enc" --input-type "$fmt" --output-type "$fmt" "$plain" > "secrets/$enc.tmp"
      mv "secrets/$enc.tmp" "secrets/$enc"; echo "encrypted: $plain -> secrets/$enc" ;;
    decrypt)
      [ -f "secrets/$enc" ] || { echo "skip (no encrypted copy): $plain"; continue; }
      if [ -e "$plain" ] && [ "$force" != "--force" ]; then echo "exists, not overwritten: $plain"; continue; fi
      mkdir -p "$(dirname "$plain")"
      (umask 077; sops decrypt --input-type "$fmt" --output-type "$fmt" "secrets/$enc" > "$plain.tmp")
      mv "$plain.tmp" "$plain"; echo "decrypted: secrets/$enc -> $plain" ;;
    status)
      if [ ! -f "$plain" ]; then echo "missing plaintext: $plain"
      elif [ ! -f "secrets/$enc" ]; then echo "not encrypted yet: $plain"
      elif sops decrypt --input-type "$fmt" --output-type "$fmt" "secrets/$enc" 2>/dev/null | cmp -s - "$plain"; then echo "in sync: $plain"
      else echo "CHANGED since last encrypt: $plain"; fi ;;
    *) echo "usage: $0 encrypt|decrypt [--force]|status" >&2; exit 2 ;;
  esac
done
