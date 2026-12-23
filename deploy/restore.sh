#!/bin/sh
set -eu
# initdb needs a passwd entry, even for an arbitrary Unraid UID.
if ! id -un >/dev/null 2>&1; then
    umask 077
    printf 'drill:x:%s:%s:Drill:/tmp:/bin/false\n' "$(id -u)" "$(id -g)" > /tmp/drill.passwd
    export NSS_WRAPPER_PASSWD=/tmp/drill.passwd NSS_WRAPPER_GROUP=/etc/group
    export LD_PRELOAD=/libnss_wrapper.so
fi
exec python /restore.py "$@"
