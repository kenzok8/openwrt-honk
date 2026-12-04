#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-only
set -eu

REPO="kenzok8/openwrt-honk"
# 取最近 10 个 release 再过滤，而不是 /releases?per_page=1 或 /releases/latest：
# 前者会抓到 CI 的 source-*/candidate-* 预发布（只有源码包、没有安装包），
# 后者在全部为预发布时返回 404。这里只要非预发布、且 tag 形如 v2026.xx… 的正式版。
GH_API_LIST="https://api.github.com/repos/${REPO}/releases?per_page=10"
GH_API_TAG="https://api.github.com/repos/${REPO}/releases/tags"
GH_PROXY="${GH_PROXY:-https://ghfast.top/}"
GH_API_PROXY="${GH_API_PROXY:-}"
GEO_FEED="https://down.dllkids.xyz/openwrt-feed"
# BTF 必须按内核版本取：feed 只留最新一版，跨系列时没法用，这里按 uname -r 精确取。
BTF_RELEASE="https://github.com/kenzok8/vmlinux-btf/releases/download/latest"
TMP_DIR="/tmp/honk-install"

get_text() {
	if command -v curl >/dev/null 2>&1; then curl -fsSL --connect-timeout 10 --max-time 30 "$1" 2>/dev/null; else wget -qO- "$1" 2>/dev/null; fi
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
	# Note: --allow-untrusted is used at install time because these packages are
	# built in CI and signed with an ephemeral key the device does not trust.
	# Downloads go through a proxy by default; retry to survive flaky networks.
	if command -v curl >/dev/null 2>&1; then curl -fL --connect-timeout 10 --max-time 300 --retry 5 --retry-delay 10 --retry-all-errors "$url" -o "$out"; else wget -qO "$out" "$url"; fi
}

proxy_url() {
	case "$1" in
		https://github.com/*) printf '%s%s\n' "$GH_PROXY" "$1" ;;
		https://api.github.com/*) printf '%s%s\n' "$GH_API_PROXY" "$1" ;;
		*) printf '%s\n' "$1" ;;
	esac
}

# 先走镜像，失败再直连 GitHub：镜像（ghfast 之类的加速站）经常抖，
# 单次尝试会让用户以为"脚本坏了"。
download_github() {
	_dl_url="$1"; _dl_out="$2"
	if download_file "$(proxy_url "$_dl_url")" "$_dl_out"; then
		return 0
	fi
	if [ -n "$GH_PROXY" ]; then
		echo "镜像下载失败，改用直连 GitHub 重试" >&2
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

# honk-core 用 CO-RE eBPF，两个位置任一有 BTF 就能跑：固件自带，或 vmlinux-btf 包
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
	# 版本号里没有 X.Y（SNAPSHOT 之类）时按 25.12 处理：我们只发 25.12 的包
	[ -n "$SDK" ] || SDK="25.12"

	if [ "$PM" = apk ]; then
		EXT=apk
	else
		EXT=ipk
	fi

	echo "检测到：架构 $ARCH · SDK $SDK · $PM"

	release_list="$(fetch_text "$GH_API_LIST")"
	[ -n "$release_list" ] || { sleep 2; release_list="$(fetch_text "$GH_API_LIST")"; }
	[ -n "$release_list" ] || {
		echo "无法获取 Release 列表：api.github.com 没给出数据（被拦截或被限流）。" >&2
		echo "直连 api.github.com 能通就重试；不行换代理：GH_API_PROXY=https://你的代理/ wget -O - ... | ash" >&2
		exit 1
	}

	# 两个通道的 tag 前缀不同：稳定通道 v<年份>.<月>.<日>，实验通道 linux66-<版本>。
	# 不用 jq（设备上不一定有），只用 awk 逐个 tag_name 扫；uclient-fetch 拿到的是
	# 单行紧凑 JSON，所以不能按行配对，整段读进缓冲后按位置切。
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
				# prerelease 紧跟在同一条记录的 tag_name 之后，取第一处即可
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
			echo "换网络或挂代理后重试：GH_PROXY=https://你的加速站/ wget -O - ... | ash" >&2
		fi
		exit 1
	fi
	echo "使用正式版：$stable_tag"

	release_json="$(fetch_text "$GH_API_TAG/$stable_tag")"
	[ -n "$release_json" ] || { echo "无法获取 Release $stable_tag 的信息。" >&2; exit 1; }

	# 从 release assets 里挑出本机架构的 honk 与 luci-app-honk。
	# 注意：honk 模式必须排除 luci-app-honk，否则 head -n 1 可能抓错包。
	honk_asset="$(printf '%s' "$release_json" | grep -oE "\"browser_download_url\": *\"[^\"]*honk[^\"]*${ARCH}\.${EXT}\"" | grep -v "luci-app-honk" | sed -E 's/.*"([^"]+)".*/\1/' | head -n 1)"
	# luci 是 noarch，但 APK 资产仍带架构后缀；优先取本机架构，其次任意一个。
	luci_asset="$(printf '%s' "$release_json" | grep -oE "\"browser_download_url\": *\"[^\"]*luci-app-honk[^\"]*${ARCH}\.${EXT}\"" | sed -E 's/.*"([^"]+)".*/\1/' | head -n 1)"
	if [ -z "$luci_asset" ]; then
		# IPK 是 _all.ipk，或其它架构的 noarch APK。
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

	mkdir -p "$TMP_DIR"
	honk_file="$TMP_DIR/$(basename "$honk_asset")"
	luci_file="$TMP_DIR/$(basename "$luci_asset")"

	echo "下载 $honk_asset"
	download_github "$honk_asset" "$honk_file"
	echo "下载 $luci_asset"
	download_github "$luci_asset" "$luci_file"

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

	# 内核没编 BTF 时补装 vmlinux-btf；同系列可用，跨系列不能用。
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
