#!/bin/bash
# Run modules/lua/sandbox.lua on a user script with kernel isolation.
# usage: sandbox.sh <script-file> <output-file> [run-token]

set -u

script=$1
out=$2
token=${3:-}

root=$(cd "$(dirname "$0")/../.." && pwd)
luajit=$(command -v luajit || echo /usr/bin/luajit)
sandbox=$root/modules/lua/sandbox.lua

# Hard limits, inherited by bwrap and the sandboxed process.
# -v stays until the call runs inside a cgroup-limited systemd scope.
ulimit -c 0 -t 3 -v 25000

if ! command -v bwrap > /dev/null 2>&1; then
	# Fail closed: without namespaces the script could read config/*.lua.
	printf 'ERR:lua sandbox needs bwrap, which is not installed on this host\n' > "$out"
	exit 1
fi

exec bwrap \
	--die-with-parent --unshare-all --unshare-user --clearenv \
	--proc /proc --dev /dev --tmpfs /tmp \
	--ro-bind /usr /usr \
	--symlink /usr/lib /lib --symlink /usr/lib64 /lib64 \
	--ro-bind "$sandbox" /sandbox.lua \
	--ro-bind "$script" /script.lua \
	--chdir / \
	"$luajit" /sandbox.lua /script.lua ${token:+"$token"} > "$out"
