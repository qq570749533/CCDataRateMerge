#!/bin/sh
# 免 brew / 免 dpkg-deb：从 theos staging 用 tar + 手写 ar 组装 deb。
# 供 macos-15-intel 入口使用（那边 brew 装 dpkg/ldid 太慢）。
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

STAGE=".theos/_"
[ -d "$STAGE" ] || { echo "缺少 ${STAGE}，先 make all/stage"; exit 1; }

VERSION=$(awk '/^Version:/{print $2; exit}' control)
PKG="com.ccdatarate_${VERSION}_iphoneos-arm64e.deb"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/root" "$WORK/pkg"
cp -R "$STAGE/." "$WORK/root/"

# 摊平 var/jb 前缀（rootless staging 带前缀）
if [ -d "$WORK/root/var/jb" ]; then
    (cd "$WORK/root/var/jb" && find . -mindepth 1 -maxdepth 1 -exec cp -R {} "$WORK/root/" \;)
    rm -rf "$WORK/root/var"
fi

# control：统一写死架构与 Installed-Size
mkdir -p "$WORK/root/DEBIAN"
cp control "$WORK/root/DEBIAN/control"
sed -e '/^Architecture:/d' -e '/^Installed-Size:/d' "$WORK/root/DEBIAN/control" > "$WORK/root/DEBIAN/control.new"
mv "$WORK/root/DEBIAN/control.new" "$WORK/root/DEBIAN/control"
printf 'Architecture: iphoneos-arm64e\n' >> "$WORK/root/DEBIAN/control"
printf 'Installed-Size: %s\n' "$(du -sk "$WORK/root" | cut -f1)" >> "$WORK/root/DEBIAN/control"
chmod 0755 "$WORK/root/DEBIAN"
chmod 0644 "$WORK/root/DEBIAN/control"

# ad-hoc 重签 dylib（系统 codesign，sha256）
find "$WORK/root" -name '*.dylib' -type f | while read -r f; do
    codesign -f -s - --digest-algorithm sha256 -i "$(basename "$f")" "$f" >/dev/null 2>&1 || echo "签名失败: $f"
done

if tar --version 2>/dev/null | grep -q 'GNU tar'; then
    TAR_OWN="--owner=0 --group=0"
else
    TAR_OWN="--uid 0 --gid 0"
fi
printf '2.0\n' > "$WORK/pkg/debian-binary"
(cd "$WORK/root/DEBIAN" && COPYFILE_DISABLE=1 tar $TAR_OWN --format=ustar -cJf "$WORK/pkg/control.tar.xz" ./control)
(cd "$WORK/root" && COPYFILE_DISABLE=1 tar $TAR_OWN --format=ustar -cJf "$WORK/pkg/data.tar.xz" ./Library)

mkdir -p packages
rm -f "packages/$PKG"
# 手写 ar 归档：macOS 的 ar 会写 BSD 扩展名，dpkg 不认
python3 - "$ROOT/packages/$PKG" "$WORK/pkg/debian-binary" "$WORK/pkg/control.tar.xz" "$WORK/pkg/data.tar.xz" <<'PY_AR'
import sys, os
out, members = sys.argv[1], sys.argv[2:]
with open(out, 'wb') as fp:
    fp.write(b'!<arch>\n')
    for path in members:
        data = open(path, 'rb').read()
        name = os.path.basename(path)
        header = ('%-16s%-12d%-6d%-6d%-8s%-10d`\n' % (name, 0, 0, 0, '100644', len(data))).encode()
        assert len(header) == 60, header
        fp.write(header)
        fp.write(data)
        if len(data) % 2:
            fp.write(b'\n')
PY_AR
echo "已生成 packages/$PKG"
