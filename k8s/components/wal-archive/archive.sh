#!/bin/sh
set -eu
umask 077

src=$1
name=$2
sysid=$(pg_controldata . | sed -n 's/^Database system identifier: *//p')
test -n "$sysid"
dir=/wal-archive/$sysid/wal
mkdir -p "$dir"
dest=$dir/$name.gz

if [ -e "$dest" ]; then
  gzip -dc "$dest" | cmp -s - "$src"
  sync "$dest" "$dir"
  exit 0
fi

tmp=$dir/.$name.$$.tmp
trap 'rm -f "$tmp"' EXIT
gzip -c "$src" >"$tmp"
sync "$tmp"
ln "$tmp" "$dest"
sync "$dir"
