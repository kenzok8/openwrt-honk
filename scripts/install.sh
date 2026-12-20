#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-only
set -eu

REPO="kenzok8/openwrt-honk"
# Not ?per_page=1 (may hit CI source-* prereleases) nor /releases/latest (404 if all are prereleases).
GH_API_LIST="https://api.github.com/repos/${REPO}/releases?per_page=10"
GH_API_TAG="https://api.github.com/repos/${REPO}/releases/tags"
GH_PROXY="${GH_PROXY-https://gh-proxy.com/}"
GH_API_PROXY="${GH_API_PROXY-$GH_PROXY}"
# Our own feed, reachable from mainland China; GitHub is only the fallback
GEO_FEED="https://down.dllkids.xyz/openwrt-feed"
# The feed keeps only the latest BTF, but it must match the kernel series.
BTF_RELEASE="https://github.com/kenzok8/vmlinux-btf/releases/download/latest"
TMP_DIR="/tmp/honk-install"

get_text() {
	if command -v curl >/dev/null 2>&1; then curl -fsSL --connect-timeout 10 --max-time 30 "$1" 2>/dev/null; else wget -T 20 -qO- "$1" 2>/dev/null; fi
}

fetch_text() {
	url="$1"
	mirror="$(proxy_url "$url")"
	get_text "$url" && return 0
	[ "$mirror" != "$url" ] && get_text "$mirror"
	return 0
}

download_file() {
	url="$1"; out="$2"
	# Packages are signed with an ephemeral CI key, hence --allow-untrusted later.
	if command -v curl >/dev/null 2>&1; then curl -fL --connect-timeout 10 --max-time 300 --retry 2 --retry-delay 3 --retry-all-errors "$url" -o "$out"; else wget -T 30 -qO "$out" "$url"; fi
}

proxy_url() {
	case "$1" in
		https://github.com/*) printf '%s%s\n' "$GH_PROXY" "$1" ;;
		https://api.github.com/*) printf '%s%s\n' "$GH_API_PROXY" "$1" ;;
		*) printf '%s\n' "$1" ;;
	esac
}

# Mirrors can die at any time, so fall back to GitHub directly
download_github() {
	_dl_url="$1"; _dl_out="$2"
	if download_file "$(proxy_url "$_dl_url")" "$_dl_out"; then
		return 0
	fi
	if [ -n "$GH_PROXY" ]; then
		echo "加速站下载失败，改用直连 GitHub 重试" >&2
		download_file "$_dl_url" "$_dl_out"
		return $?
	fi
	return 1
}

detect_sdk() {
	[ -r /etc/openwrt_release ] || return 1
	release="$(sed -n "s/^DISTRIB_RELEASE=['\"]\([^'\"]*\)['\"].*/\1/p" /etc/openwrt_release | head -n 1)"
	printf '%s\n' "$release" | grep -Eo '[0-9]+\.[0-9]+' | head -n 1
}

detect_manager() {
	sdk="$(detect_sdk || true)"
	case "$sdk" in
		2[5-9].*|[3-9][0-9].*)
			if command -v apk >/dev/null 2>&1; then echo apk; return; fi ;;
	esac
	if command -v opkg >/dev/null 2>&1; then echo opkg; return; fi
	if command -v apk >/dev/null 2>&1; then echo apk; return; fi
	echo unsupported
}

detect_arch() {
	pm="$1"
	if [ "$pm" = opkg ]; then
		opkg print-architecture | awk '/^arch / {print $2}' | tail -n 1
		return
	fi
	sed -n "s/^DISTRIB_ARCH=['\"]\([^'\"]*\)['\"].*/\1/p" /etc/openwrt_release 2>/dev/null | head -n 1
}

fallback_arch() {
	case "$1" in
		aarch64_generic) return 1 ;;
		aarch64_*) printf 'aarch64_generic\n' ;;
		*) return 1 ;;
	esac
}

geodata_installed() {
	[ -s /usr/share/v2ray/geoip.dat ] && [ -s /usr/share/v2ray/geosite.dat ] || return 1
	if [ "$PM" = apk ]; then
		apk info -e v2ray-geoip >/dev/null 2>&1 && apk info -e v2ray-geosite >/dev/null 2>&1
	else
		opkg list-installed v2ray-geoip | grep -q '^v2ray-geoip - ' &&
			opkg list-installed v2ray-geosite | grep -q '^v2ray-geosite - '
	fi
}

# honk-core uses CO-RE eBPF and needs BTF from either the firmware or the vmlinux-btf package
btf_present() {
	[ -r /sys/kernel/btf/vmlinux ] || [ -r /usr/lib/debug/boot/vmlinux ]
}

apk_file_version() {
	metadata="$(apk --allow-untrusted adbdump "$1")" || return 1
	name="$(printf '%s\n' "$metadata" | sed -n 's/^  name: //p' | head -n 1)"
	version="$(printf '%s\n' "$metadata" | sed -n 's/^  version: //p' | head -n 1)"
	[ "$name" = "$2" ] && [ -n "$version" ] || return 1
	printf '%s\n' "$version"
}

apk_installed_version() {
	apk list --installed "$1" | awk -v expected="$1-$2" '$1 == expected { found = 1 } END { exit !found }'
}

print_install_hint() {
	_output="$1"
	echo "安装失败（$PM 退出码 ${install_rc}）。上面几行就是原始报错，请完整贴到" >&2
	echo "https://github.com/${REPO}/issues ，我们照着报错看。" >&2
	_missing="$(printf '%s\n' "$_output" | sed -n 's/^  \([^ ]*\) (no such package):$/\1/p')"
	if [ -n "$_missing" ]; then
		echo "这些依赖在你的软件源里不存在：" >&2
		printf '%s\n' "$_missing" | sed 's/^/  /' >&2
		if ! printf '%s\n' "$_missing" | grep -qv '^kmod-'; then
			echo "它们是内核模块，跟内核版本绑死：先 apk update；仍缺说明源里没有和 $(uname -r) 匹配的那一版，" >&2
			echo "只能换与该内核同源的固件，或用同一棵内核源码树出这几个包。" >&2
		else
			echo "先 apk update 刷新索引；仍缺说明固件分支跟这个包不一致。" >&2
		fi
	elif printf '%s\n' "$_output" | grep -qE 'unable to select packages|satisfy_dependencies_for|kernel'; then
		echo "这类报错通常不是固件坏了，而是插件的依赖版本和设备固件对不上：" >&2
		echo "依赖包名与内核版本都会随固件分支（24.10 / 25.12 …）变化，附上" >&2
		echo "cat /etc/openwrt_release 的输出会更容易对照。" >&2
	fi
}

kernel_ok() {
	release="$(uname -r)"
	major="${release%%.*}"
	minor="${release#*.}"
	minor="${minor%%.*}"
	case "$major" in ''|*[!0-9]*) return 1 ;; esac
	case "$minor" in ''|*[!0-9]*) return 1 ;; esac
	patch="${release#*.}"; patch="${patch#*.}"; patch="${patch%%.*}"
	case "$patch" in ''|*[!0-9]*) patch=0 ;; esac
	case "$PM" in
		apk) [ "$major" -gt 6 ] || { [ "$major" -eq 6 ] && [ "$minor" -ge 12 ]; } ;;
		*)   [ "$major" -gt 6 ] || { [ "$major" -eq 6 ] && { [ "$minor" -gt 6 ] || { [ "$minor" -eq 6 ] && [ "$patch" -ge 40 ]; }; }; } ;;
	esac
}

# A directory may hold several versions: take the newest
newest_in_listing() {
	printf '%s\n' "$1" | grep -oE "[\"/>]$2[-_][0-9][^\"/<>]*\.${EXT}" | awk '
		{
			name = substr($0, 2)
			if (!match(name, /[0-9][0-9.]*-r[0-9]+/)) next
			n = split(substr(name, RSTART, RLENGTH), part, /[.r-]+/)
			key = ""
			for (i = 1; i <= 8; i++) key = key sprintf("%08d", i <= n ? part[i] : 0)
			if (key > best) { best = key; pick = name }
		}
		END { if (pick != "") print pick }
	'
}

fetch_from_feed() {
	if [ "$PM" = apk ]; then
		feed_sdk=25.12
		feed_arches="$ARCH $(fallback_arch "$ARCH" || true)"
	else
		feed_sdk=24.10
		feed_arches="$ARCH"
	fi
	for feed_arch in $feed_arches; do
		feed_dir="$GEO_FEED/honk/$feed_sdk/$feed_arch"
		feed_listing="$(get_text "$feed_dir/" || true)"
		honk_name="$(newest_in_listing "$feed_listing" honk)"
		luci_name="$(newest_in_listing "$feed_listing" luci-app-honk)"
		[ -n "$honk_name" ] && [ -n "$luci_name" ] || continue
		honk_file="$TMP_DIR/$honk_name"
		luci_file="$TMP_DIR/$luci_name"
		echo "下载 $feed_dir/$honk_name"
		download_file "$feed_dir/$honk_name" "$honk_file" || continue
		echo "下载 $feed_dir/$luci_name"
		download_file "$feed_dir/$luci_name" "$luci_file" || continue
		return 0
	done
	echo "软件源不可用，改从 GitHub Release 下载" >&2
	return 1
}

fetch_from_github() {
	release_list="$(fetch_text "$GH_API_LIST")"
	[ -n "$release_list" ] || { sleep 2; release_list="$(fetch_text "$GH_API_LIST")"; }
	[ -n "$release_list" ] || {
		echo "无法获取 Release 列表：api.github.com 没给出数据（被拦截或被限流）。" >&2
		echo "稍后重试，或换加速站：wget -O - ... | GH_PROXY=https://你的加速站/ ash" >&2
		exit 1
	}

	# No jq on the device, and uclient-fetch returns single-line JSON: cut by position.
	if [ "$PM" = apk ]; then
		tag_re='^v[0-9][0-9][0-9][0-9]\.'
		require_stable=1
	else
		tag_re='^linux66-'
		require_stable=0
	fi
	stable_tag="$(printf '%s' "$release_list" | awk -v re="$tag_re" -v need="$require_stable" '
		{ buf = buf $0 "\n" }
		END {
			pos = 1
			while (match(substr(buf, pos), /"tag_name"[ \t]*:[ \t]*"/) > 0) {
				pos += RSTART + RLENGTH - 1
				tail = substr(buf, pos)
				tag = substr(tail, 1, index(tail, "\"") - 1)
				if (tag !~ re) continue
				if (need == 1) {
					flag = (match(tail, /"prerelease"[ \t]*:[ \t]*[a-z]+/) > 0) ? substr(tail, RSTART, RLENGTH) : ""
					if (flag !~ /false$/) continue
				}
				print tag
				exit
			}
		}
	')"
	if [ -z "$stable_tag" ]; then
		if printf '%s' "$release_list" | grep -q '"tag_name"'; then
			echo "Release 列表里没有可用的正式版（通道：$PM）。" >&2
		else
			echo "取到的不是 GitHub 的 Release 数据（可能被网络拦截，返回了错误页）。" >&2
			echo "稍后重试，或换加速站：wget -O - ... | GH_PROXY=https://你的加速站/ ash" >&2
		fi
		exit 1
	fi
	echo "使用正式版：$stable_tag"

	release_json="$(fetch_text "$GH_API_TAG/$stable_tag")"
	[ -n "$release_json" ] || { echo "无法获取 Release $stable_tag 的信息。" >&2; exit 1; }

	# Exclude luci-app-honk, or head -n 1 may take the wrong package.
	honk_asset="$(printf '%s' "$release_json" | grep -oE "\"browser_download_url\": *\"[^\"]*honk[^\"]*${ARCH}\.${EXT}\"" | grep -v "luci-app-honk" | sed -E 's/.*"([^"]+)".*/\1/' | head -n 1)"
	luci_asset="$(printf '%s' "$release_json" | grep -oE "\"browser_download_url\": *\"[^\"]*luci-app-honk[^\"]*${ARCH}\.${EXT}\"" | sed -E 's/.*"([^"]+)".*/\1/' | head -n 1)"
	if [ -z "$luci_asset" ]; then
		luci_asset="$(printf '%s' "$release_json" | grep -oE "\"browser_download_url\": *\"[^\"]*luci-app-honk[^\"]*\.${EXT}\"" | sed -E 's/.*"([^"]+)".*/\1/' | head -n 1)"
	fi

	if [ -z "$honk_asset" ] && [ "$PM" = apk ]; then
		alt="$(fallback_arch "$ARCH" || true)"
		if [ -n "$alt" ]; then
			echo "架构 $ARCH 无独立包，回退到 ${alt}。"
			honk_asset="$(printf '%s' "$release_json" | grep -oE "\"browser_download_url\": *\"[^\"]*honk[^\"]*${alt}\.apk\"" | grep -v "luci-app-honk" | sed -E 's/.*"([^"]+)".*/\1/' | head -n 1)"
		fi
	fi

	[ -n "$honk_asset" ] || { echo "未找到 $ARCH 的 honk 包。" >&2; exit 1; }
	[ -n "$luci_asset" ] || { echo "未找到 luci-app-honk 包。" >&2; exit 1; }

	honk_file="$TMP_DIR/$(basename "$honk_asset")"
	luci_file="$TMP_DIR/$(basename "$luci_asset")"

	echo "下载 $honk_asset"
	download_github "$honk_asset" "$honk_file"
	echo "下载 $luci_asset"
	download_github "$luci_asset" "$luci_file"
}

main() {
	PM="$(detect_manager)"
	[ "$PM" = unsupported ] && { echo "无法识别包管理器（opkg/apk）。" >&2; exit 1; }

	if ! kernel_ok; then
		if [ "$PM" = apk ]; then
			echo "当前内核 $(uname -r) 低于稳定通道的要求：需要 Linux 6.12 及以上（OpenWrt / ImmortalWrt 25.12）。" >&2
		else
			echo "当前内核 $(uname -r) 低于实验通道的要求：需要 Linux 6.6.40 及以上（OpenWrt 24.10）。" >&2
		fi
		echo "请先升级固件再安装。" >&2
		exit 1
	fi

	ARCH="$(detect_arch "$PM")"
	[ -n "$ARCH" ] || { echo "无法识别架构。" >&2; exit 1; }

	SDK="$(detect_sdk || true)"
	[ -n "$SDK" ] || SDK="25.12"

	if [ "$PM" = apk ]; then
		EXT=apk
	else
		EXT=ipk
	fi

	echo "检测到：架构 $ARCH · SDK $SDK · $PM"

	rm -rf "$TMP_DIR"
	mkdir -p "$TMP_DIR"
	# /tmp lives in RAM
	trap 'rm -rf "$TMP_DIR"' EXIT
	fetch_from_feed || fetch_from_github

	set -- "$honk_file" "$luci_file"
	if geodata_installed; then
		echo "复用已安装的 v2ray-geoip/geosite 数据。"
	else
		geo_dir="$GEO_FEED/$SDK/$ARCH"
		geo_listing="$(fetch_text "$geo_dir/" || true)"
		for pkg in v2ray-geoip v2ray-geosite; do
			if [ "$PM" = apk ]; then
				geo_name="$(printf '%s\n' "$geo_listing" | grep -oE "${pkg}-[0-9][^\"/<]*\\.apk" | head -n 1)"
			else
				geo_name="$(printf '%s\n' "$geo_listing" | grep -oE "${pkg}_[^\"/<]*_all\\.ipk" | head -n 1)"
			fi
			if [ -z "$geo_name" ]; then
				echo "未找到 $pkg 的 $SDK/$ARCH 安装包，将尝试设备现有软件源。" >&2
				continue
			fi
			geo_file="$TMP_DIR/$geo_name"
			echo "下载 $geo_dir/$geo_name"
			if download_file "$geo_dir/$geo_name" "$geo_file"; then
				if [ "$PM" = apk ]; then apk --allow-untrusted verify "$geo_file" || exit 1; fi
				set -- "$@" "$geo_file"
			else
				echo "$pkg 下载失败，将尝试设备现有软件源。" >&2
			fi
		done
	fi

	if ! btf_present; then
		kernel_release="$(uname -r | sed 's/-.*//')"
		echo "内核没有自带 BTF，尝试补装 vmlinux-btf。"
		btf_dir="$GEO_FEED/$SDK/$ARCH"
		if [ "$PM" = apk ]; then
			btf_pattern='vmlinux-btf-[0-9][^"/<]*\.apk'
			btf_remote="vmlinux-btf-${kernel_release}-r1-${ARCH}.apk"
		else
			btf_pattern="vmlinux-btf_[^\"/<]*_${ARCH}\\.ipk"
			btf_remote="vmlinux-btf_${kernel_release}-r1_${ARCH}.ipk"
		fi
		btf_file=""; btf_note=""
		btf_name="$(fetch_text "$btf_dir/" | grep -oE "$btf_pattern" | head -n 1)"
		btf_kernel="$(printf '%s\n' "$btf_name" | sed -E 's/^vmlinux-btf[-_]([0-9][0-9.]*)[-_].*/\1/')"
		if [ -n "$btf_name" ] && [ "${btf_kernel%.*}" = "${kernel_release%.*}" ]; then
			echo "下载 $btf_dir/$btf_name"
			if download_file "$btf_dir/$btf_name" "$TMP_DIR/$btf_name"; then
				btf_file="$TMP_DIR/$btf_name"
				[ "$btf_kernel" = "$kernel_release" ] || btf_note="按内核 ${btf_kernel} 编译"
			fi
		elif download_github "$BTF_RELEASE/$btf_remote" "$TMP_DIR/$btf_remote"; then
			btf_file="$TMP_DIR/$btf_remote"
		else
			echo "没有内核 $kernel_release 的 vmlinux-btf（软件源里是 ${btf_kernel:-无}）。" >&2
			echo "用当前内核源码生成一份，或换自带 BTF 的固件：https://github.com/kenzok8/vmlinux-btf" >&2
		fi
		if [ -n "$btf_file" ]; then
			if [ "$PM" = apk ]; then apk --allow-untrusted verify "$btf_file" || exit 1; fi
			set -- "$@" "$btf_file"
			echo "已加入安装：${btf_file##*/}${btf_note:+（${btf_note}）}"
		fi
		[ -n "$btf_note" ] && echo "补丁位不同的 BTF 一般能用；异常时删 /usr/lib/debug/boot/vmlinux 再试。" >&2
	fi

	echo "安装 honk、luci-app-honk 及所需依赖包"
	was_running=0
	if pidof honk-core >/dev/null 2>&1; then
		was_running=1
	fi
	install_rc=0
	if [ "$PM" = apk ]; then
		apk update >/dev/null 2>&1 || echo "apk update 失败，依赖可能解析不到。" >&2
	else
		opkg update >/dev/null 2>&1 || echo "opkg update 失败，依赖可能解析不到。" >&2
	fi
	if [ "$PM" = apk ]; then
		apk --allow-untrusted verify "$honk_file" "$luci_file" || exit 1
		honk_version="$(apk_file_version "$honk_file" honk)" || exit 1
		luci_version="$(apk_file_version "$luci_file" luci-app-honk)" || exit 1
		install_output="$(apk add --allow-untrusted "$@" 2>&1)" || install_rc=$?
	else
		install_output="$(opkg install "$@" 2>&1)" || install_rc=$?
	fi
	printf '%s\n' "$install_output"
	if [ "$install_rc" -ne 0 ]; then
		print_install_hint "$install_output"
	fi

	if [ "$PM" = apk ]; then
		apk_installed_version honk "$honk_version" && apk_installed_version luci-app-honk "$luci_version" || {
			echo "apk 安装失败：目标版本未全部装入（退出码 ${install_rc}）。" >&2
			exit 1
		}
		if [ "$install_rc" -ne 0 ] && printf '%s\n' "$install_output" | grep -q '^ERROR:'; then
			echo "apk 安装脚本或依赖报错（退出码 ${install_rc}），请检查上方错误。" >&2
			exit "$install_rc"
		fi
	else
		[ "$install_rc" -eq 0 ] || exit "$install_rc"
	fi
	[ -x /usr/bin/honk-core ] && /usr/bin/honk-core --version >/dev/null 2>&1 &&
		[ -x /etc/init.d/honk ] && [ -x /usr/libexec/rpcd/honk ] &&
		[ -s /usr/share/doona/index.html ] &&
		[ -s /www/luci-static/resources/view/honk/overview.js ] &&
		jsonfilter -i /usr/share/rpcd/acl.d/luci-app-honk.json -e '@' >/dev/null 2>&1 &&
		jsonfilter -i /usr/share/luci/menu.d/luci-app-honk.json -e '@' >/dev/null 2>&1 || {
			echo "安装后 Honk 或 LuCI 关键文件缺失或无效。" >&2
			exit 1
		}
	geodata_installed || { echo "安装后缺少 v2ray-geoip/geosite 数据。" >&2; exit 1; }
	if [ "$PM" = apk ] && [ "$install_rc" -ne 0 ]; then
		echo "目标包已核对安装完成；但 apk 仍返回退出码 ${install_rc}，请另行检查设备的包管理器状态。" >&2
	fi

	if [ "$was_running" = 1 ] && [ "$(uci -q get honk.main.enabled 2>/dev/null || echo 0)" = 1 ]; then
		echo "升级前 Honk 正在运行，正在重启加载新版本..."
		/etc/init.d/honk restart || echo "警告：Honk 自动重启未完成，请在 LuCI 概览页手动启动。" >&2
	fi

	echo "完成。"
}

main "$@"
