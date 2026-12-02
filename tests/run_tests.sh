#!/bin/bash
# Интеграционные тесты ntfsshift на файлах-образах. Реальные диски не трогаются.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/.build/release/ntfsshift"
T="${TMPDIR:-/tmp}/ntfsshift-tests"
rm -rf "$T"; mkdir -p "$T"; cd "$T"
PASS=0; FAIL=0
ok()   { echo "✅ $1"; PASS=$((PASS+1)); }
bad()  { echo "❌ $1"; FAIL=$((FAIL+1)); }
mk()   { python3 -I "$ROOT/tests/make_image.py" "$@"; }
ver()  { python3 -I "$ROOT/tests/verify.py" "$@"; }
clean_state() { rm -rf ./ntfsshift-state-* ./ntfsshift-backup-*; }

move() { # img part [ss] [extra env...]
  local img=$1 part=$2 ss=${3:-512}
  echo yes | "$BIN" move "$img" --part "$part" --sector-size "$ss" > "$T/log.txt" 2>&1
}
resume() {
  local img=$1 part=$2 ss=${3:-512}
  echo "продолжить" | "$BIN" move "$img" --part "$part" --sector-size "$ss" >> "$T/log.txt" 2>&1
}

echo "== 1. info / plan"
mk base.img
"$BIN" info base.img > info.txt 2>&1 && grep -q "dirty bit снят" info.txt && grep -q "журнал закрыт чисто" info.txt \
  && grep -q "гибернации нет" info.txt && grep -q "(свободно)" info.txt && ok "info" || { bad "info"; cat info.txt; }
"$BIN" plan base.img --part 2 > plan.txt 2>&1 && grep -q "Готово к переносу" plan.txt && ok "plan" || { bad "plan"; cat plan.txt; }
cp base.img untouched.img
cmp -s base.img untouched.img && ok "info/plan ничего не пишут" || bad "info/plan изменили образ"

echo "== 2. перенос s2 (вариант 1)"
cp base.img a.img; clean_state
move a.img 2 && ver base.img a.img 512 2 && ok "перенос s2" || { bad "перенос s2"; tail -20 log.txt; }
echo yes | "$BIN" move a.img --part 2 > again.txt 2>&1; grep -q "уже завершён" again.txt && ok "повторный запуск: уже завершено" || { bad "повторный запуск"; cat again.txt; }

echo "== 3. затем s3 (вариант 2: s2 и s3 вплотную)"
move a.img 3 && ver base.img a.img 512 2,3 && ok "перенос s3 после s2" || { bad "перенос s3"; tail -20 log.txt; }
clean_state; cp a.img a2.img
move a2.img 2 ; grep -q "уже прижат" log.txt && ok "отказ: раздел уже прижат" || { bad "нет отказа для прижатого"; tail -5 log.txt; }
cmp -s a.img a2.img && ok "  …и образ не изменён" || bad "  образ изменён"

echo "== 4. сбои посреди копирования и продолжение"
MiB=1048576
for mode in before after torn; do
  for at in 0 $((20*MiB)) $((41*MiB)) $((63*MiB)); do
    cp base.img c.img; clean_state
    NTFSSHIFT_TEST_CRASH_AT=$at NTFSSHIFT_TEST_CRASH_MODE=$mode move c.img 2
    rc=$?
    if [ $rc -ne 99 ]; then bad "сбой $mode@$at не сымитирован (rc=$rc)"; tail -5 log.txt; continue; fi
    resume c.img 2 && ver base.img c.img 512 2 > /dev/null && ok "сбой $mode @ $((at/MiB)) MiB → продолжение" \
      || { bad "сбой $mode @ $at"; tail -8 log.txt; }
  done
done
# Два сбоя подряд
cp base.img c.img; clean_state
NTFSSHIFT_TEST_CRASH_AT=$((25*MiB)) NTFSSHIFT_TEST_CRASH_MODE=torn move c.img 2
echo "продолжить" | NTFSSHIFT_TEST_CRASH_AT=$((50*MiB)) NTFSSHIFT_TEST_CRASH_MODE=torn "$BIN" move c.img --part 2 >> log.txt 2>&1
resume c.img 2 && ver base.img c.img 512 2 > /dev/null && ok "два сбоя подряд → продолжение" || { bad "два сбоя"; tail -8 log.txt; }

echo "== 5. продолжение на чужом образе отклоняется"
cp base.img c.img; clean_state
NTFSSHIFT_TEST_CRASH_AT=$((30*MiB)) move c.img 2
mk other.img --gap-mib 40 ; python3 -I - <<'EOF'
d=bytearray(open('other.img','rb').read()); s=open('c.img','rb').read()
d[:34*512]=s[:34*512]; d[-33*512:]=s[-33*512:]; open('other.img','wb').write(d)
EOF
# в other.img другой контент в области данных, GPT та же
python3 -I -c "
import random;d=bytearray(open('other.img','rb').read());o=9*1048576
d[o:o+1048576]=random.Random(5).randbytes(1048576);open('other.img','wb').write(d)"
resume other.img 2; grep -q "контрольная сумма первого блока не совпадает" log.txt && ok "чужой диск при продолжении отклонён" || { bad "чужой диск принят"; tail -5 log.txt; }

echo "== 6. отказы по состоянию NTFS"
for flag in dirty hiber unclean "hiber --attrlist"; do
  mk r.img --$flag; cp r.img r0.img; clean_state
  move r.img 2; rc=$?
  if [ $rc -eq 2 ] && cmp -s r.img r0.img && grep -q "Отказ" log.txt; then ok "отказ: --$flag"; else bad "нет отказа: --$flag (rc=$rc)"; tail -8 log.txt; fi
done
mk r.img --attrlist; clean_state
"$BIN" plan r.img --part 2 | grep -q "гибернации нет" && ok "hiberfil через \$ATTRIBUTE_LIST читается" || bad "attrlist"

echo "== 7. 4K-секторы"
mk k.img --ss 4096; cp k.img k0.img; clean_state
move k.img 2 4096 && ver k0.img k.img 4096 2 && ok "4096-байтные секторы" || { bad "4096"; tail -10 log.txt; }

echo "== 8. маленький зазор (2 MiB) — мелкие блоки, проверка безопасности параметров"
mk g.img --gap-mib 2; cp g.img g0.img; clean_state
NTFSSHIFT_TEST_CRASH_AT=$((33*MiB)) NTFSSHIFT_TEST_CRASH_MODE=torn move g.img 2
resume g.img 2 && ver g0.img g.img 512 2 && ok "зазор 2 MiB + сбой" || { bad "зазор 2 MiB"; tail -10 log.txt; }

echo "== 9. отмена подтверждения"
cp base.img n.img; clean_state
echo no | "$BIN" move n.img --part 2 > log.txt 2>&1
cmp -s base.img n.img && grep -q "Отменено" log.txt && ok "отмена — образ не изменён" || bad "отмена"

echo
echo "Итого: $PASS ✅, $FAIL ❌"
[ $FAIL -eq 0 ]
