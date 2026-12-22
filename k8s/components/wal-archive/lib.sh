#!/bin/sh
stamp_now() {
  date -u +%Y%m%dT%H%M%SZ
}

stamp_epoch() {
  date -u -d "$(printf '%s' "$1" | sed 's/^\(....\)\(..\)\(..\)T\(..\)\(..\)\(..\)Z$/\1-\2-\3 \4:\5:\6 UTC/')" +%s
}
