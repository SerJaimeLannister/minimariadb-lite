#!/bin/sh
# The APK root is already trimmed. h9's web archive cannot store symlinks:
# retain their targets at the original paths when resolvable, and let
# busybox recreate its applet links when the browser shell starts.
set -eu
src=$1 dst=$2
mkdir -p "$dst"
(cd "$src" && tar -cf - .) | (cd "$dst" && tar -xpf -)
find "$dst" -type l -exec sh -c '
    root=$1; shift
    for link do
        target=$(readlink "$link")
        case "$target" in
            /*) target=$root$target ;;
            *) target=${link%/*}/$target ;;
        esac
        rm "$link"
        if [ -f "$target" ]; then
            case "$target" in */busybox) ;; *) cp -p "$target" "$link" ;; esac
        fi
    done
' sh "$dst" {} +
mkdir -p "$dst/var/run"
