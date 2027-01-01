#!/system/bin/sh
# 在 Android 的 root shell 中运行：sh nabu-update.sh backup 或 update
set -eu

die() { printf '%s\n' "$*" >&2; exit 1; }
unset LD_PRELOAD LD_LIBRARY_PATH ENV BASH_ENV
export PATH=/system/bin
umask 022

T=/data/data/com.termux/files/usr/bin
B=/data/adb/ksu/bin/busybox
ROOT_DEV=/dev/block/by-name/linux
EFI_DEV=/dev/block/by-name/esp
M=/data/local/tmp/nabu-root

case "${1:-}" in
    backup|update) action=$1 ;;
    *) die '用法：/system/bin/sh nabu-update.sh backup|update' ;;
esac
[ "$(id -u)" = 0 ] || die '请先在 Termux 中执行 su。'
if [ "$action" = update ]; then
    [ -t 0 ] || die 'update 需要终端，以便确认 pacman 的升级提示。'
fi

# 复用本 shell 看得见的挂载。新增挂载随私有命名空间一起释放。
case "$#:${2:-}" in
    1:)
        parent_namespace=$(readlink /proc/self/ns/mnt)
        # Android mksh 不把 exec 打开的 fd 9 传给外部命令。让 flock 自己打开设备。
        status=0
        "$T/flock" --nonblock --conflict-exit-code 75 --close "$ROOT_DEV" \
            "$T/unshare" --mount --propagation private \
            /system/bin/sh "$0" "$action" --private "$parent_namespace" || status=$?
        [ "$status" != 75 ] || die '已有 nabu-update 任务在运行。'
        exit "$status" ;;
    3:--private)
        [ "$3" != "$(readlink /proc/self/ns/mnt)" ] || die '未进入私有挂载命名空间。' ;;
    *) die '用法：/system/bin/sh nabu-update.sh backup|update' ;;
esac

device_of() { "$T/stat" -L -c %d "$1"; }
root_device=$("$T/stat" -L -c %r "$ROOT_DEV")
efi_device=$("$T/stat" -L -c %r "$EFI_DEV")

mkdir -p "$M"
if [ "$(device_of "$M")" != "$root_device" ]; then
    [ -z "$(ls -A "$M")" ] || die "$M 已有内容，且不是 Arch 根分区。"
    mount -t ext4 -o rw "$ROOT_DEV" "$M"
fi
[ "$(device_of "$M")" = "$root_device" ] || die 'Arch 根分区在当前 shell 中不可见。'
[ -w "$M/var/lib/nabu-backup/repository" ] || die '备份仓库需要可写的 Arch 根分区。'

efi_mount=$M/boot/efi
if [ "$(device_of "$efi_mount")" = "$root_device" ]; then
    efi_options=ro
    [ "$action" = backup ] || efi_options=rw
    mount -t vfat -o "$efi_options" "$EFI_DEV" "$efi_mount"
fi
[ "$(device_of "$efi_mount")" = "$efi_device" ] || die 'EFI 在当前 shell 中不可见，停止备份和升级。'
[ -s "$efi_mount/EFI/arch/arch-linux-nabu.efi" ] || die 'EFI 缺少现有的 arch-linux-nabu.efi。'
if [ "$action" = update ]; then
    [ -w "$efi_mount" ] || die '更新需要可写的 EFI 分区。'
fi

# 补齐 chroot 的运行目录。/run/lock 供原有 nabu-backup 加锁。
# Android toybox 会尝试用 loop 挂载字符设备，bind 操作用 KernelSU 的 BusyBox。
mount -t tmpfs -o mode=755,nosuid tmpfs "$M/dev"
for name in null zero random urandom full tty ptmx; do
    : > "$M/dev/$name"
    "$B" mount --bind "/dev/$name" "$M/dev/$name"
done
mkdir "$M/dev/pts" "$M/dev/shm"
"$B" mount --bind /dev/pts "$M/dev/pts"
mount -t tmpfs -o mode=1777,nosuid,nodev tmpfs "$M/dev/shm"
ln -s /proc/self/fd "$M/dev/fd"
ln -s fd/0 "$M/dev/stdin"
ln -s fd/1 "$M/dev/stdout"
ln -s fd/2 "$M/dev/stderr"
for name in proc sys; do
    "$B" mount --bind "/$name" "$M/$name"
    "$B" mount -o remount,bind,ro "/$name" "$M/$name"
done
mount -t tmpfs -o mode=755,nosuid,nodev tmpfs "$M/run"
mkdir "$M/run/lock"
mount -t tmpfs -o mode=1777,nosuid,nodev tmpfs "$M/tmp"

arch() (
    if [ "$1" = --pacman-mtab ]; then
        shift
        # mksh 的 $$ 在子 shell 中不变，从 proc 取实际 PID。
        read -r pacman_pid unused < /proc/self/stat
        "$B" mount --bind "$M/run/nabu-pacman.mtab" "$M/proc/$pacman_pid/mounts"
    fi
    exec /system/bin/env -i HOME=/root USER=root LOGNAME=root LANG=C \
        PATH=/usr/local/bin:/usr/bin:/bin TERM="${TERM:-xterm-256color}" \
        SYSTEMD_OFFLINE=1 /system/bin/chroot "$M" "$@"
)

if [ "$action" = backup ]; then
    arch /usr/local/bin/nabu-backup backup
    sync
    exit 0
fi

# Arch 的 resolv.conf 指向 /run/systemd/resolve/resolv.conf。
# 将 Android 默认网络的 DNS 写到临时 /run，也可用 NABU_DNS 指定。
dns=${NABU_DNS:-}
if [ -z "$dns" ]; then
    dns=$(dumpsys connectivity | awk '
        /Active default network:/ { network = $NF }
        /DnsAddresses: \[/ && !found && network != "" && index($0, "network{" network "}") {
            sub(/^.*DnsAddresses: \[/, "")
            sub(/\].*$/, "")
            gsub(/[\/,]/, " ")
            print
            found = 1
        }')
fi
[ -n "$(printf '%s' "$dns" | tr -d '[:space:]')" ] || die '读不到 Android 默认网络的 DNS，可通过 NABU_DNS 指定。'
mkdir -p "$M/run/systemd/resolve"
printf '%s\n' "$dns" | awk '{ for (i=1; i<=NF; i++) print "nameserver", $i }' > "$M/run/systemd/resolve/resolv.conf"

# 保留原有 PreTransaction 钩子。它调用 nabu-backup pre-upgrade，
# Restic 或保留策略失败时，AbortOnFail 会中止这笔升级事务。
hookdir=$(arch /usr/bin/pacman-conf HookDir)
case "$hookdir" in
    /etc/pacman.d/hooks|/etc/pacman.d/hooks/) ;;
    *) die 'pacman 的 HookDir 已变更，无法确认会加载原有备份钩子。' ;;
esac
hook=$M/etc/pacman.d/hooks/00-nabu-restic-pre-upgrade.hook
grep -qxF 'Exec = /usr/local/bin/nabu-backup pre-upgrade' "$hook" &&
    grep -qxF 'AbortOnFail' "$hook" || die '找不到原来的升级前备份钩子。'

set -- /usr/bin/pacman -Syu
if ! arch /usr/bin/awk '$2 == "/" {root=1} $2 == "/boot/efi" {efi=1} END {exit !(root && efi)}' /etc/mtab; then
    # 这台 Android 有时不向 chroot 暴露挂载表。根据上面已核对的挂载
    # 补全 pacman 进程自己的 /proc/self/mounts，供 CheckSpace 查询真实文件系统。
    case "$(readlink "$M/etc/mtab")" in
        ../proc/self/mounts|/proc/self/mounts) ;;
        *) die 'Arch 的 /etc/mtab 不指向 /proc/self/mounts，无法补全挂载表。' ;;
    esac
    cat > "$M/run/nabu-pacman.mtab" <<EOF
$ROOT_DEV / ext4 rw 0 0
$EFI_DEV /boot/efi vfat rw 0 0
tmpfs /dev tmpfs rw 0 0
devpts /dev/pts devpts rw 0 0
tmpfs /dev/shm tmpfs rw 0 0
proc /proc proc ro 0 0
sysfs /sys sysfs ro 0 0
tmpfs /run tmpfs rw 0 0
tmpfs /tmp tmpfs rw 0 0
EOF
    set -- --pacman-mtab "$@"
fi
arch "$@"
sync
