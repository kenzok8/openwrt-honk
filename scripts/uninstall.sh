#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-only
# Remove honk, its LuCI app and runtime leftovers. Config is kept unless HONK_PURGE=1 is set.
set -eu

PURGE="${HONK_PURGE:-0}"
CRONTAB="/etc/crontabs/root"

if [ -x /etc/init.d/honk ]; then
	/etc/init.d/honk stop >/dev/null 2>&1 || true
	/etc/init.d/honk disable >/dev/null 2>&1 || true
fi

if command -v apk >/dev/null 2>&1; then
	apk del luci-app-honk honk || true
elif command -v opkg >/dev/null 2>&1; then
	opkg remove luci-app-honk honk || true
else
	echo "未找到包管理器（opkg/apk）。" >&2
	exit 1
fi

# Never delete files of a package that is still installed: it corrupts the package database
if [ -e /usr/bin/honk-core ] || [ -e /usr/share/luci/menu.d/luci-app-honk.json ]; then
	echo "没有卸载干净，可能有其他包依赖 honk，请看上面的报错。" >&2
	exit 1
fi

if [ -f "$CRONTAB" ] && grep -q 'luci-app-honk' "$CRONTAB"; then
	sed -i '/luci-app-honk/d' "$CRONTAB"
	/etc/init.d/cron restart >/dev/null 2>&1 || true
fi

rm -rf /tmp/honk-* /tmp/.honk-upd-* /tmp/luci-app-honk.* \
	/tmp/luci-indexcache* /tmp/luci-modulecache /usr/share/luci-app-honk

if [ "$PURGE" = 1 ]; then
	rm -rf /etc/honk
	rm -f /etc/config/honk /etc/config/honk-opkg
	echo "已卸载 honk 与 luci-app-honk，配置已删除。"
else
	echo "已卸载 honk 与 luci-app-honk，配置保留在 /etc/honk 和 /etc/config/honk（加 HONK_PURGE=1 重跑可删除）。"
fi
