#!/bin/sh
# A temporary HOME isolates files, but cfprefsd and the keychain still belong
# to the logged-in user. Reject direct access before running any test code.
set -eu
binary=$1
shift
swiftc -D LUMA_TESTING "$@" -o "$binary"
nm -u "$binary" > "$binary.imports"
awk '
    /UserDefaults|CFPreferences|AppStorage|SecItem(Add|Delete|CopyMatching|Update)|SecKeychain/ { print; unsafe=1 }
    END {
        if (!NR || unsafe) {
            print "Refusing to run a test without verified preferences and keychain isolation"
            exit 1
        }
    }
' "$binary.imports" >&2
