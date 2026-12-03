#!/bin/bash
# What OpenWrt 25.12 has fixed since this firmware's base: commits on the
# upstream openwrt-25.12 branch after the merge base of HEAD, the kernel
# version, new 25.12 point releases, and the commits on the packages and
# luci feeds after the commits pinned in feeds.conf.default. Commits that
# name a CVE or a security fix are listed separately, marked when they
# touch a package the firmware ships.
#
#   scripts/clusterbox/upstream-report.sh [MANIFEST] > report.md
#
# Run from a full (blobless is enough) clone of this repository.
# MANIFEST: the image's package manifest ("name - version" lines, the
# firmware.manifest of a CI build); without it only the board config's
# packages count as shipped.
#
# Exit status: 0 nothing new, 10 updates without security relevance,
# 20 a kernel update, a new point release or a security commit for a
# shipped package. Anything else is an error.

set -euo pipefail
BRANCH=openwrt-25.12
CORE_URL=https://github.com/openwrt/openwrt.git
SEC='CVE-[0-9]{4}-[0-9]{4,}|[Ss]ecurity|[Vv]ulnerab'
MANIFEST=${1:-}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Shipped package names: manifest, else the board config.
if [ -n "$MANIFEST" ] && [ -s "$MANIFEST" ]; then
	sed -n 's/^\([^ ]*\) - .*/\1/p' "$MANIFEST" | sort -u > "$work/shipped"
	src="image manifest ($(wc -l < "$work/shipped") packages)"
else
	sed -n 's/^CONFIG_PACKAGE_\([^=]*\)=y/\1/p' config/BoardConfig/cluster-box-config | sort -u > "$work/shipped"
	src="board config only ($(wc -l < "$work/shipped") packages; no manifest)"
fi

# shipped SUBJECT: true when the "pkg:" prefix of a commit subject names a
# shipped package (also lib<pkg>*, <pkg>-*, and binary names that start
# with it, e.g. openssl -> libopenssl3).
shipped() {
	local p=${1%%:*}
	case "$1" in *:*) ;; *) return 1 ;; esac
	p=${p##* }
	[ -n "$p" ] || return 1
	grep -qxE "(lib)?${p//./\\.}([-0-9].*)?" "$work/shipped"
}

status=0
bump() { [ "$1" -gt "$status" ] && status=$1; return 0; }
cves() { grep -oE 'CVE-[0-9]{4}-[0-9]{4,}' | sort -u | paste -sd' ' -; }

# list RANGE DIR: commits of RANGE in DIR, security ones flagged.
list() {
	local range=$1 dir=$2 n
	n=$(git -C "$dir" rev-list --count "$range")
	echo "$n new commits."
	[ "$n" = 0 ] && return 0
	bump 10
	echo
	local any=
	while read -r h; do
		local subj body c mark
		subj=$(git -C "$dir" log -1 --format=%s "$h")
		body=$(git -C "$dir" log -1 --format=%B "$h")
		grep -qE "$SEC" <<<"$body" || continue
		c=$(echo "$body" | cves || true)
		if shipped "$subj"; then mark='**shipped**'; bump 20; else mark='not shipped'; fi
		[ -n "$any" ] || { echo "Security-relevant:"; echo; any=1; }
		echo "* \`${h:0:10}\` $subj ($mark${c:+; $c})"
	done < <(git -C "$dir" rev-list --reverse "$range")
	[ -n "$any" ] || echo "No commit names a CVE or a security fix."
	echo
	echo "<details><summary>All commits</summary>"
	echo
	git -C "$dir" log --reverse --format='* `%h` %s' "$range"
	echo
	echo "</details>"
}

echo "# Upstream OpenWrt 25.12 since this firmware"
echo
echo "$(date -u '+%F %H:%MZ'), firmware \`$(git rev-parse --short=10 HEAD)\`; shipped packages from the $src."
echo

# Core.
git fetch -q --filter=blob:none "$CORE_URL" "+refs/heads/$BRANCH:refs/remotes/upstream-report/$BRANCH" \
	"+refs/tags/v25.12.*:refs/tags/v25.12.*" 2>/dev/null ||
	git fetch -q "$CORE_URL" "+refs/heads/$BRANCH:refs/remotes/upstream-report/$BRANCH" "+refs/tags/v25.12.*:refs/tags/v25.12.*"
up=refs/remotes/upstream-report/$BRANCH
base=$(git merge-base HEAD "$up")
echo "## Core (\`$BRANCH\`)"
echo
echo "Base \`${base:0:10}\` ($(git log -1 --format=%cs "$base")), upstream head \`$(git rev-parse --short=10 "$up")\` ($(git log -1 --format=%cs "$up"))."
echo
kv() { git show "$1:target/linux/generic/kernel-6.12" 2>/dev/null | sed -n 's/^LINUX_VERSION-6.12 = \(.*\)/6.12\1/p'; }
k0=$(kv "$base"); k1=$(kv "$up")
if [ "$k0" != "$k1" ]; then
	echo "**Kernel: $k0 → $k1** (stable updates carry most kernel CVE fixes:"
	echo "[changelog](https://cdn.kernel.org/pub/linux/kernel/v6.x/ChangeLog-$k1))."
	bump 20
else
	echo "Kernel: $k0 (unchanged)."
fi
echo
newtags=
for t in $(git tag -l 'v25.12.*' | sort -V); do
	git merge-base --is-ancestor "$t" HEAD 2>/dev/null || git merge-base --is-ancestor "$t" "$base" || newtags="$newtags $t"
done
if [ -n "$newtags" ]; then
	echo "**New point release(s) not in this firmware:**$newtags."
	bump 20
else
	echo "Newest point release: $(git tag -l 'v25.12.*' | sort -V | tail -1) (its fixes are in the base)."
fi
echo
list "$base..$up" .
echo

# Feeds.
grep -E '^src-git' feeds.conf.default | while read -r _ name spec; do
	url=${spec%^*} pin=${spec##*^}
	case "$url" in
	*feed/packages.git) gh=https://github.com/openwrt/packages.git ;;
	*project/luci.git) gh=https://github.com/openwrt/luci.git ;;
	*) gh=$url ;;
	esac
	d="$work/$name"
	git clone -q --filter=blob:none --single-branch -b "$BRANCH" "$gh" "$d" 2>/dev/null ||
		git clone -q --filter=blob:none --single-branch -b "$BRANCH" "$url" "$d"
	git -C "$d" cat-file -e "$pin^{commit}" 2>/dev/null || git -C "$d" fetch -q origin "$pin"
	echo "## Feed \`$name\`"
	echo
	echo "Pinned \`${pin:0:10}\` ($(git -C "$d" log -1 --format=%cs "$pin")), head \`$(git -C "$d" rev-parse --short=10 HEAD)\` ($(git -C "$d" log -1 --format=%cs HEAD))."
	echo
	list "$pin..HEAD" "$d"
	echo
	echo "$status" > "$work/status.$name"
done
for f in "$work"/status.*; do [ -f "$f" ] && bump "$(cat "$f")"; done

echo "## Verdict"
echo
case $status in
0) echo "Nothing new upstream." ;;
10) echo "Updates upstream, none flagged as security-relevant for this firmware." ;;
20) echo "**Security-relevant updates upstream** (kernel, point release or a security commit for a shipped package): sync the base and the feeds, build and release." ;;
esac
exit "$status"
