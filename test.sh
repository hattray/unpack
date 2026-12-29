#!/bin/bash
# Exercises the installed app's extractor. Usage: test.sh <new empty folder> [real.rar]
# Works only inside the given folder and deletes nothing.
U=/Applications/Unpack.app/Contents/MacOS/Unpack
mkdir "$1" || exit 1
T=$(cd "$1" && pwd -P) || exit 1
fails=0
ok() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: got [$2] want [$3]"; fails=1; fi; }
mkdir -p "$T/src/My Folder/sub"; cd "$T/src" || exit 1
echo hello > "My Folder/a.txt"; echo "नमस्ते" > "My Folder/sub/राम é.txt"; ln -s a.txt "My Folder/link"
xattr -w user.demo x "My Folder/a.txt"; echo 1 > one.txt; echo 2 > two.txt

try() { # name, archive file name, command that creates it
  mkdir "$T/$1"; f="$T/$1/$2"; shift 2; n=$(basename "$(dirname "$f")")
  "$@" "$f" "My Folder"; r=$("$U" --extract "$f" < /dev/null)
  ok "$n" "$(same "$r")" ""; }
# Looks files up by name, since é may be stored in composed or decomposed form (same file to macOS).
same() { (cd "My Folder" && find . -type f) | while read -r p; do cmp "My Folder/$p" "$1/$p" 2>&1; done
  [ "$(readlink "$1/link")" = a.txt ] || echo "link missing"
  [ "$(find "$1" -type f | wc -l)" = "$(find "My Folder" -type f | wc -l)" ] || echo "file count differs"; }
finder() { ditto -c -k --sequesterRsrc --keepParent "$2" "$1"; }
try finder-zip x.zip finder
try plain-zip x.zip zip -qry
try 7z x.7z bsdtar --format 7zip -cf
try tar x.tar bsdtar -cf
try tar.gz x.tar.gz bsdtar -czf
try tbz2 x.tbz2 bsdtar -cjf
try tar.xz x.tar.xz bsdtar -cJf

mkdir -p "$T/deep/er/zips"; O="$T/deep/er/zips"
zip -q "$O/multi.zip" one.txt two.txt; zip -q -P secret "$O/locked.zip" one.txt; cd "$O" || exit 1
ok "loose files get a folder" "$("$U" --extract multi.zip)" "$O/multi"
ok "never overwrites" "$("$U" --extract multi.zip)" "$O/multi 2"
xattr -w com.apple.quarantine "0081;00000000;Test;" multi.zip
r=$("$U" --extract multi.zip); ok "keeps download mark" "$(xattr -p com.apple.quarantine "$r/one.txt")" "0081;00000000;Test;"
r=$("$U" --extract locked.zip secret); ok "right password" "$(cat "$r")" 1
ok "wrong password" "$("$U" --extract locked.zip nope)" "ERROR needsPassword"
head -c 60 multi.zip > broken.zip; "$U" --extract broken.zip > /dev/null; ok "damaged file reports error" $? 1
# "../" from the staging folder would land inside $T/deep if it were ever honoured.
python3 -I -c "import zipfile;z=zipfile.ZipFile('evil.zip','w');z.writestr('../../escaped.txt','x')"
"$U" --extract evil.zip > /dev/null; ok "parent-path entry refused" "$?$(find "$T" -name escaped.txt)" 1
if [ -n "$2" ]; then cp "$2" real.rar; r=$("$U" --extract real.rar); ok "real rar" $? 0
  ok "rar file count" "$(find "$r" -type f | wc -l | tr -d ' ')" "$(bsdtar -tvf real.rar | grep -c '^-')"; fi
ok "no leftovers" "$(find "$T" -name '.unpack*')" ""
exit $fails
