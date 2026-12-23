#!/usr/bin/env python3
"""화면 문구 번역 검사: Sources/App의 L("…") 원문과 Resources/*.lproj/Localizable.strings를 비교합니다.

사용법:
  scripts/check-localization.py              모든 언어 검사 (문제가 있으면 종료 코드 1)
  scripts/check-localization.py --missing en 그 언어에 빠진 원문만 출력
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HANGUL = re.compile("[가-힣]")
# 번역하지 않는 파일: 자막 내용 판별용 단어, 개발용 성능 보고서
SKIP = {"PerfTest.swift", "SoundTags.swift", "TranscriptPostProcessor.swift", "AdCut.swift", "Localization.swift"}


def parse_string(s, i):
    """s[i]의 문자열 리터럴을 읽어 (끝 위치, 조각 목록)을 돌려줌. 조각은 (글자?, 시작, 끝)."""
    quote = '"""' if s.startswith('"""', i) else '"'
    j = start = i + len(quote)
    parts = []
    while True:
        if s.startswith(quote, j):
            parts.append((True, start, j))
            return j + len(quote), parts
        if s[j] == "\\":
            if s[j + 1] == "(":
                end = skip_parens(s, j + 1)
                parts += [(True, start, j), (False, j + 2, end - 1)]
                j = start = end
            else:
                j += 2
            continue
        j += 1


def skip_parens(s, i):
    depth = 0
    while True:
        if s[i] == '"':
            i = parse_string(s, i)[0]
            continue
        depth += {"(": 1, ")": -1}.get(s[i], 0)
        i += 1
        if depth == 0:
            return i


def literals(s, i=0, end=None):
    end = len(s) if end is None else end
    while i < end:
        if s.startswith("//", i):
            i = s.find("\n", i)
            if i < 0:
                return
        elif s.startswith("/*", i):
            i = s.index("*/", i) + 2
        elif s[i] == "#" and (m := re.match(r'(#+)"', s[i:i + 6])):
            i = s.index('"' + m[1], i + len(m[0])) + 1 + len(m[1])
        elif s[i] == '"':
            stop, parts = parse_string(s, i)
            yield i, parts
            for text, a, b in parts:
                if not text:
                    yield from literals(s, a, b)
            i = stop
        else:
            i += 1


def unescape(s):
    s = re.sub(r"\\u\{([0-9a-fA-F]+)\}", lambda m: chr(int(m[1], 16)), s)
    return re.sub(r"\\(.)", lambda m: {"n": "\n", "t": "\t"}.get(m[1], m[1]), s)


def source_keys():
    keys, bare = {}, []
    for path in sorted((ROOT / "Sources/App").rglob("*.swift")):
        s = path.read_text(encoding="utf-8")
        for pos, parts in literals(s):
            if not any(t and HANGUL.search(s[a:b]) for t, a, b in parts):
                continue
            where = f"{path.relative_to(ROOT)}:{s.count(chr(10), 0, pos) + 1}"
            line = s[s.rfind("\n", 0, pos) + 1:pos]
            n, key = 0, ""
            for text, a, b in parts:
                if text:
                    key += unescape(s[a:b])
                else:
                    n += 1
                    key += "{%d}" % n
            if s[:pos].endswith("L("):
                keys.setdefault(key, where)
            elif path.name in SKIP:
                continue
            elif re.search(r"\bcase \w+ = \"?$|, \w+ = $", line) or "static let categories" in line:
                keys.setdefault(key, where)          # 저장값으로도 쓰는 이름: L(key:)로 번역
            elif path.name == "Models.swift" and re.search(r'^\s*(\("[\w-]+", |case "[\w-]+".*: return )$', line):
                continue                             # 한국어 화면에서만 쓰는 언어 이름
            elif not re.match(r"\s*case $", line) and not re.search(r"Cue\(start.*text: $|contains\($", line):
                bare.append(f"{where}: {key}")
    return keys, bare


def load_strings(path):
    out, dup = {}, []
    for m in re.finditer(r'^"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)";\s*$', path.read_text(encoding="utf-8"), re.M):
        key = unescape(m[1])
        if key in out:
            dup.append(key)
        out[key] = unescape(m[2])
    return out, dup


def marks(s):
    """값 자리({1})와 String(format:) 표시(%.1f, %@)"""
    return sorted(re.findall(r"\{\d+\}|%(?:\.\d+f|@)", s))


def main():
    keys, bare = source_keys()
    if sys.argv[1:2] == ["--missing"]:
        have = load_strings(ROOT / f"Resources/{sys.argv[2]}.lproj/Localizable.strings")[0]
        print("\n".join(repr(k) for k in keys if not have.get(k)))
        return 0
    problems = [f"번역 처리 안 된 문구  {b}" for b in bare]
    tables = sorted(p for p in (ROOT / "Resources").glob("*.lproj/Localizable.strings") if p.parent.name != "ko.lproj")
    for path in tables:
        lang = path.parent.stem
        table, dup = load_strings(path)
        problems += [f"{lang}: 빠짐  {k!r}  ({w})" for k, w in keys.items() if not table.get(k)]
        problems += [f"{lang}: 쓰지 않음  {k!r}" for k in table if k not in keys]
        problems += [f"{lang}: 중복  {k!r}" for k in dup]
        problems += [f"{lang}: 값 자리 불일치  {k!r} → {v!r}" for k, v in table.items() if marks(k) != marks(v)]
        problems += [f"{lang}: 한글이 남음  {v!r}" for v in table.values() if HANGUL.search(v)]
    print("\n".join(problems) or f"✓ 문구 {len(keys)}개, 번역 {len(tables)}개 언어: 빠진 번역 없음")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
