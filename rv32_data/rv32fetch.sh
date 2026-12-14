#!/bin/sh
# rv32fetch -- neofetch-style system info for mini-rv32ima Linux.
# POSIX sh, no awk/bash/arrays: only busybox applets present in the image.

c0='\033[0m'
c1='\033[1;36m'
c2='\033[1;32m'
c3='\033[1;33m'
c4='\033[1;35m'

printf '%b' "$c1"
cat <<'EOF'

   ____ ___  ____   ___  _   _
  |  _ \_ _| |  _ \ / _ \| \ | |
  | |_) | |  | |_) | | | |  \| |
  |  _ <| |  |  _ <| |_| | |\  |
  |_| \____| |_| \_\\___/|_| \_|

EOF
printf '%b' "$c0"

user=$(id -un 2>/dev/null)
host=$(hostname 2>/dev/null)
[ -z "$user" ] && user=root
[ -z "$host" ] && host=rv32

printf '  %b%s@%s%b\n' "$c1" "$user" "$host" "$c0"
printf '  ----------------------------\n'

distro=$(grep PRETTY_NAME /etc/os-release 2>/dev/null | cut -d'"' -f 2)
[ -z "$distro" ] && distro=$(uname -s)

kernel=$(uname -sr)
arch=$(uname -m)

secs=$(cut -d' ' -f1 /proc/uptime 2>/dev/null)
secs=${secs%%.*}
[ -z "$secs" ] && secs=0
mins=$((secs / 60))
hrs=$((mins / 60))
mins=$((mins % 60))

set -- $(free -m 2>/dev/null | sed -n '2p')
memtotal=$2
memused=$3
[ -z "$memtotal" ] && memtotal='?'
[ -z "$memused" ] && memused='?'

cores=$(nproc 2>/dev/null)
[ -z "$cores" ] && cores=1

bins=$(ls /bin 2>/dev/null | wc -l)
usrbins=$(ls /usr/bin 2>/dev/null | wc -l)
pkgs=$((bins + usrbins))

shell=$(basename "$0")

row() { printf '  %b%-10s%b%s\n' "$c2" "$1" "$c0" "$2"; }

row 'OS' "$distro"
row 'Host' 'mini-rv32ima (Garry'"'"'s Mod)'
row 'Kernel' "$kernel"
row 'Uptime' "${hrs}h ${mins}m"
row 'CPU' "RV32IMA (${cores} core) @ 2.00 BogoMIPS"
row 'Memory' "${memused}M / ${memtotal}M"
row 'Shell' "$shell"
row 'Packages' "$pkgs busybox applets"
row 'Arch' "$arch"
row 'Terminal' 'RV32Term (Derma)'

printf '\n  '
i=0
while [ "$i" -lt 8 ]; do
	printf '%b###%b' "$c3" "$c0"
	i=$((i + 1))
done
printf '\n\n'
