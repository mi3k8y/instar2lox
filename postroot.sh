#!/bin/bash
# Runs as root after installation: installs the Tailscale helper root-owned,
# so the loxberry user cannot change what runs via sudo.
PDIR=$3
SRC="$LBPBIN/$PDIR/tailscale-helper.sh"
DST=/usr/local/sbin/instar2lox-tailscale
if [ -f "$SRC" ]; then
  sed "s#@@LOGDIR@@#$LBPLOG/$PDIR#" "$SRC" > "$DST.tmp" && \
  install -o root -g root -m 0755 "$DST.tmp" "$DST" && rm -f "$DST.tmp"
  echo "<OK> Tailscale helper installed to $DST (Tailscale itself is only installed on request in the web UI)."
else
  echo "<WARNING> Tailscale helper not found: $SRC"
fi
exit 0
