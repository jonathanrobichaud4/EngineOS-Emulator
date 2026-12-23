# shellcheck shell=bash
# Setting a deck up from a firmware file, installing EngineX, and telling dropped files apart.

# EngineX's Update .img for the newer decks (SC LIVE 4 and so on, the only form since EngineX 5.4) is
# its data bundle with a 128-byte header: this magic, the SHA-256 of the rest, the model and the
# version, a line each. The rest is the same .tar.gz as before.
ENGINEX_IMG_MAGIC=ENGINEX_DATA_BUNDLE_IMG_V1
is_enginex_img() { [ "$(head -c ${#ENGINEX_IMG_MAGIC} "$1" 2>/dev/null | tr -d '\0')" = "$ENGINEX_IMG_MAGIC" ]; }

# The Engine OS release the deck's firmware is ("5.4.0"), from the build string in Engine itself.
engine_version() {
    LC_ALL=C grep -aoE -m1 '[0-9]+\.[0-9]+\.[0-9]+\.[0-9a-f]{10}' "$R/usr/Engine/Engine" 2>/dev/null | head -n1 | cut -d. -f1-3 || :
}
# EngineX 5.4.0.x patches Engine 5.4.0's code and screens, 5.3.0.x those of 5.3.0. Prints what's
# wrong when the EngineX version in $1 isn't for this deck's Engine (nothing when it fits, or when
# either version is unknown).
enginex_mismatch() {
    local have base; have=$(engine_version); base=$(printf %s "$1" | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+' || :)
    [ -z "$have" ] || [ -z "$base" ] || [ "$have" = "$base" ] ||
        printf '%s\n' "EngineX $1 is made for Engine OS $base, and this deck has $have"
}

# The CPU an ELF file is for (its e_machine), to tell a 64-bit deck's EngineX from a 32-bit one's.
elf_machine() { od -An -tu2 -j18 -N2 "$1" 2>/dev/null | tr -d ' '; }

# Stops when the unpacked EngineX bundle in $1 can't go on this deck. On a deck install.sh checks
# this against the devicetree, and fetches a newer Engine OS to flash when the deck's is too old;
# the emulator can't flash, so it says what to do instead.
check_bundle() {
    local dir=$1 model problem cpu
    model=$(tr -d ' \r\n' < "$dir/model" 2>/dev/null || :)
    if [ -n "$model" ]; then
        case " $(model_get "$PRODUCT" enginex) " in
            *" $model "*) ;;
            *) die "this EngineX is for the $model, and the deck is a $(product_name "$PRODUCT"). Use the $(model_get "$PRODUCT" enginex | cut -d' ' -f1) one." ;;
        esac
    fi
    cpu=$(elf_machine "$dir/lib/libengine-ui-hook.so")
    [ -z "$cpu" ] || [ "$cpu" = "$(elf_machine "$R/usr/Engine/Engine")" ] || die "this EngineX is for a deck with another processor"
    problem=$(enginex_mismatch "$(head -n1 "$dir/version.txt" 2>/dev/null || :)")
    [ -z "$problem" ] || die "$problem. Set the deck up with the matching Engine OS firmware first, or use the EngineX for the one it has."
}

install_bundle() {
    local src=$1 tmp
    [ -e "$src" ] || die "no such bundle: $src"
    [ -d "$R/usr/Engine" ] || die "run setup first"
    # EngineX is built from the SC LIVE 4 firmware: on a deck with other firmware (the Prime 4's)
    # it would swap that Engine for the SC LIVE 4 one. Which models take it is in the models.
    [ -n "$(model_get "$PRODUCT" enginex)" ] || die "EngineX is made for the SC LIVE 4 firmware, so it can't go on a $(product_name "$PRODUCT") deck. Use it on an SC LIVE 4 (or, untested, a Prime 4+) deck."
    binfmt; mounts_up
    tmp=$R/tmp/emu-bundle; rm -rf "$tmp"; mkdir -p "$tmp/bin" "$tmp/x"
    # Leave nothing mounted or half unpacked when it stops below.
    # shellcheck disable=SC2064  # $tmp as it is now
    trap "rm -rf '$tmp'; running || mounts_down" EXIT
    if [ -d "$src" ]; then cp -a "$src" "$tmp/x/"
    elif is_enginex_img "$src"; then
        [ "$(head -c 128 "$src" | tr -d '\0' | sed -n 2p)" = "$(tail -c +129 "$src" | sha256sum | cut -d' ' -f1)" ] ||
            die "${src##*/} is damaged (its checksum doesn't match); download it again"
        tail -c +129 "$src" | tar -xz -C "$tmp/x" || die "couldn't unpack ${src##*/}"
    else
        case "$src" in
            *.tar.gz|*.tgz) tar -xzf "$src" -C "$tmp/x" || die "couldn't unpack ${src##*/}" ;;
            *) die "${src##*/} isn't EngineX: it's an Update .img for the SC LIVE 4, or a data bundle (.tar.gz or folder)" ;;
        esac
    fi
    local inst
    inst=$(ls "$tmp"/x/*/install.sh "$tmp"/x/install.sh 2>/dev/null | head -1 || :)
    [ -n "$inst" ] || die "no install.sh found in $src"
    check_bundle "${inst%/*}"
    # check_bundle has checked the deck, so install.sh gets no board to check (it would also want to
    # flash Engine OS). boot-activate.sh sets up what stays on /data; with systemd as PID 1 it asks
    # systemctl to start EngineX's services, otherwise it starts them itself, outside the deck's
    # network. `start` runs them, so it gets a systemctl that does nothing.
    printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/systemctl"; chmod 755 "$tmp/bin/systemctl"; echo systemd > "$tmp/pid1"
    in_root ENGINEX_COMPATIBLE=/dev/null SC5000_COMPATIBLE=/dev/null sh "${inst#"$R"}" || die "EngineX's installer failed (its message is above)"
    in_root PATH=/tmp/emu-bundle/bin:/usr/bin:/bin:/usr/sbin:/sbin \
        ENGINEX_PID1_COMM=/tmp/emu-bundle/pid1 SC5000_PID1_COMM=/tmp/emu-bundle/pid1 \
        sh /data/enginex/bundle/boot-activate.sh >/dev/null 2>&1 || :
    trap - EXIT
    rm -rf "$tmp"
    say "EngineX $(cat "$R/data/enginex/version.txt" 2>/dev/null || echo '?') installed"
    ! running || say "the deck is running; reboot it to use the new EngineX: sudo ./emu.sh ${PROFILE:+--profile $PROFILE }reboot"
}

cmd_setup() {
    need_root
    local fw=${1:-}; [ -f "$fw" ] || die "usage: sudo ./emu.sh setup FIRMWARE.img [ENGINEX]"
    # Mixed-up files are told apart before the deck that's there is replaced.
    ! is_enginex_img "$fw" || die "${fw##*/} is EngineX, not Engine OS firmware. Set the deck up with the stock firmware, then: sudo ./emu.sh ${PROFILE:+--profile $PROFILE }install $fw"
    if [ -n "${2:-}" ] && [ ! -d "$2" ]; then
        [ -f "$2" ] || die "no such bundle: $2"
        [ "$(cmd_identify "$2")" = enginex ] || die "${2##*/} isn't EngineX (an SC LIVE 4 Update .img or a data bundle .tar.gz)"
    fi
    case "$R" in /mnt/[a-z]/*) die "keep the emulator folder in your Linux home (e.g. ~/engineos-emulator), not on a Windows drive under /mnt: the rootfs needs Linux permissions and symlinks" ;; esac
    deps
    [ ! -e "$R/usr/Engine/Engine" ] || { cmd_stop >/dev/null 2>&1 || :; say "replacing existing rootfs"; mounts_down; rm -rf "$R"; }
    mkdir -p "$STATE"
    # A Windows updater .exe, a Mac updater zip or a zipped image carry the same update image;
    # QEngine's readers (engine/firmware) take it out and check the rootfs's own digest.
    local magic; magic=$(head -c4 "$fw" | od -An -tx1 | tr -d ' \n')
    case "$magic" in
        504b0304|4d5a*|377abcaf)
            say "taking the update image out of ${fw##*/}"
            python3 "$ENGINE/firmware/extract_updater.py" "$fw" "$STATE/update.img" >/dev/null ||
                die "couldn't find an update image in ${fw##*/}"
            fw="$STATE/update.img" ;;
    esac
    say "extracting rootfs from ${fw##*/} (checking its digest)"
    # "AZ01" images (Prime 4, Prime GO, SC6000) have the older container layout.
    local container=AZ0x
    [ "$(head -c 4 "$fw")" = AZ01 ] && container=AZ01
    if [ $container = AZ01 ]; then
        python3 "$ENGINE/firmware/extract_az01_rootfs.py" "$fw" "$STATE/rootfs.img" >/dev/null 2>"$STATE/extract.log" ||
            die "couldn't read ${fw##*/}: $(tail -n1 "$STATE/extract.log")"
    elif ! python3 "$ENGINE/firmware/extract_az0x_rootfs.py" "$fw" "$STATE/rootfs.img" >/dev/null 2>"$STATE/extract.log"; then
        say "note: $(tail -n1 "$STATE/extract.log"); trying the plain reader"
        python3 "$ENGINE/firmware/az0x_extract.py" "$fw" "$STATE/rootfs.img" rootfs
    fi
    # A deck set to a model this firmware can't run as follows the firmware: it becomes that
    # firmware's default model (SC LIVE 4 firmware: SC LIVE 4, Prime 4 firmware: Prime 4).
    local want=
    [ "$(model_get "$PRODUCT" container)" = $container ] || want=$(default_model_for $container)
    rm -f "$STATE/update.img"
    say "unpacking ext4 image"
    mkdir -p "$R"
    debugfs -R "rdump / $R" "$STATE/rootfs.img" >/dev/null 2>"$STATE/debugfs.log" || die "debugfs failed, see $STATE/debugfs.log"
    rm -f "$STATE/rootfs.img"
    [ -x "$R/usr/Engine/Engine" ] || die "no /usr/Engine/Engine in that firmware; is it an Engine OS update?"
    if [ -n "$want" ]; then
        say "this is $(product_name "$want") firmware, so the deck is now a $(product_name "$want") (it was set to $(product_name "$PRODUCT"))"
        PRODUCT=$want; echo "$want" > "$STATE/product"
    fi
    prepare_rootfs
    say "Engine OS ready in $R"
    [ -z "${2:-}" ] || install_bundle "$2"
    mounts_down
    say "done. Start it with: sudo ./emu.sh ${PROFILE:+--profile $PROFILE }start"
}

cmd_identify() {
    # What a dropped file is: firmware | enginex | mod | unknown
    local f=${1:-}
    [ -f "$f" ] || { echo unknown; return; }
    case "$f" in
        *.img|*.IMG)
            # inMusic update images: "AZ0x" (SC LIVE 4 and newer), "AZ01" (Prime 4, older layout).
            # EngineX's for the newer decks has its own header.
            if is_enginex_img "$f"; then echo enginex
            else case "$(head -c4 "$f" 2>/dev/null | tr -d '\0')" in AZ0x|AZ01) echo firmware ;; *) echo unknown ;; esac; fi ;;
        *.exe|*.EXE|*.zip|*.ZIP)  # inMusic's desktop updaters and zipped images (engine/firmware)
            case "$(head -c2 "$f" 2>/dev/null)" in MZ|PK) echo firmware ;; *) echo unknown ;; esac ;;
        *.tar.gz|*.tgz|*.TAR.GZ)
            local list; list=$(tar tzf "$f" 2>/dev/null | head -n 400)
            if echo "$list" | grep -q '/mod.json$\|^mod.json$'; then echo mod
            elif echo "$list" | grep -q 'install.sh$'; then echo enginex
            else echo unknown; fi ;;
        *) echo unknown ;;
    esac
}
