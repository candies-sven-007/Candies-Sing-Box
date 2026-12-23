#!/usr/bin/env bash
# 发行版识别测试：伪造 os-release，验证 OS 归族/PKG_MGR/INIT_SYS
set -u
cd "$(dirname "$0")"
# 抽取安装器中的共享识别块（第一个 detect_os 到 svc_ctl 结束）
awk '/^# =+$/{f=1} f{print} /^svc_ctl\(\) \{/{g=1} g&&/^\}$/{exit}' install.sh > /tmp/distro-extract.sh
# awk 起点可能抓到文件头注释块，改用行号法：第一个 detect_os 前的注释块起
python3 - <<'PY'
lines=open('install.sh').read().splitlines()
start=next(i for i,l in enumerate(lines) if 'Linux 全发行版识别' in l)-1
# svc_ctl 结束：setup_service_by_init 之前
end=next(i for i,l in enumerate(lines) if l.startswith('setup_service_by_init()'))
open('/tmp/distro-extract.sh','w').write('\n'.join(lines[start:end])+'\n')
PY
info(){ :; }; warn(){ :; }; err(){ echo "$*" >&2; }
# shellcheck disable=SC1091
source /tmp/distro-extract.sh

PASS=0; FAIL=0
check() { # name id id_like pretty want_os want_pkg want_init
    local name="$1" id="$2" like="$3" pretty="$4" wos="$5" wpkg="$6" winit="$7"
    local f; f=$(mktemp)
    { echo "ID=$id"; [ -n "$like" ] && echo "ID_LIKE=\"$like\""; echo "PRETTY_NAME=\"$pretty\""; echo "VERSION_ID=\"1.0\""; } > "$f"
    OS_RELEASE_FILE="$f" INIT_SYS_OVERRIDE="" detect_os
    # INIT 强提示类（openwrt/void/alpine/gentoo）在任意宿主机上都应命中；其余 init 依赖宿主机，只在 winit 非空时断言
    if [ "$OS" = "$wos" ] && [ "$PKG_MGR" = "$wpkg" ] && { [ -z "$winit" ] || [ "$INIT_SYS" = "$winit" ]; }; then
        echo "PASS: $name -> $OS/$PKG_MGR/$INIT_SYS"; PASS=$((PASS+1))
    else
        echo "FAIL: $name -> $OS/$PKG_MGR/$INIT_SYS (want $wos/$wpkg/$winit)"; FAIL=$((FAIL+1))
    fi
    rm -f "$f"
}

check Ubuntu ubuntu debian "Ubuntu 24.04 LTS" debian apt ""
check Debian debian "" "Debian GNU/Linux 12" debian apt ""
check Mint linuxmint "ubuntu debian" "Linux Mint 22" debian apt ""
check Armbian armbian debian "Armbian 24.11" debian apt ""
check Raspbian raspbian debian "Raspbian GNU/Linux 12" debian apt ""
check CentOS centos "rhel fedora" "CentOS Stream 9" redhat dnf ""
check RHEL rhel fedora "Red Hat Enterprise Linux 9" redhat dnf ""
check Rocky rocky "rhel centos fedora" "Rocky Linux 9" redhat dnf ""
check Alma almalinux "rhel centos fedora" "AlmaLinux 9" redhat dnf ""
check Fedora fedora "" "Fedora Linux 41" redhat dnf ""
check openEuler openeuler "" "openEuler 24.03" redhat dnf ""
check Arch arch "" "Arch Linux" arch pacman ""
check Manjaro manjaro arch "Manjaro Linux" arch pacman ""
check EndeavourOS endeavouros arch "EndeavourOS" arch pacman ""
check Alpine alpine "" "Alpine Linux v3.21" alpine apk openrc
check Leap opensuse-leap "suse" "openSUSE Leap 15.6" suse zypper ""
check Tumbleweed opensuse-tumbleweed "opensuse suse" "openSUSE Tumbleweed" suse zypper ""
check SLES sles suse "SUSE Linux Enterprise Server 15" suse zypper ""
check OpenWrt openwrt "" "OpenWrt 23.05" openwrt opkg procd
check NixOS nixos "" "NixOS 24.11" nixos nix ""
check Void void "" "Void Linux" void xbps runit
check Gentoo gentoo "" "Gentoo Linux" gentoo emerge ""
check Slackware slackware "" "Slackware 15.0" slackware unknown ""
check UnknownDebianLike somedistro debian "Some Distro" debian apt ""
check UnknownArchLike somedistro arch "Some Distro" arch pacman ""
check UnknownSuseLike somedistro suse "Some Distro" suse zypper ""

echo "=========================="
echo "PASS: $PASS  FAIL: $FAIL"
[ "$FAIL" = 0 ] && echo "ALL TESTS PASSED" || echo "SOME TESTS FAILED"
