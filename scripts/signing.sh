#!/bin/bash
# 서명 인증서 고르기. build.sh가 source로 불러 쓴다.
# 이름이 같은 인증서가 둘 이상이면(이름 변경 뒤 새로 발급한 경우 등) 이름으로는 구분할 수 없어 SHA-1로 다룬다.

# 표준 입력(PEM 또는 DER)으로 받은 인증서의 SHA-1 / 발급 시각(초) / 소유자 이름
cert_sha1() { openssl x509 "$@" -noout -fingerprint -sha1 2>/dev/null | sed 's/.*=//; s/://g'; }
cert_start() {
  local D
  D="$(openssl x509 "$@" -noout -startdate 2>/dev/null | sed 's/^notBefore=//')"
  LC_ALL=C date -j -u -f "%b %e %T %Y %Z" "$D" +%s 2>/dev/null || true
}
cert_owner() {
  openssl x509 "$@" -noout -subject -nameopt utf8,sep_multiline,sname 2>/dev/null \
    | sed -n 's/^ *O *= *//p' | head -1
}

# 키체인에서 서명에 쓸 인증서의 SHA-1을 출력. Developer ID가 있으면 먼저, 같은 종류면 가장 최근에 발급된 것.
# 쓸 인증서가 없으면(CI 등) 임시 서명을 뜻하는 "-"를 출력.
signing_identity() {
  local KIND VALID LINE PEM="" SHA START BEST BEST_START
  for KIND in "Developer ID Application:" "Apple Development:"; do
    VALID="$( (security find-identity -v -p codesigning 2>/dev/null || true) | grep -F "\"$KIND" | awk '{ print $2 }' || true)"
    [ -n "$VALID" ] || continue
    BEST="$(printf '%s\n' "$VALID" | head -1)"; BEST_START=0
    while IFS= read -r LINE; do
      case "$LINE" in
        "-----BEGIN CERTIFICATE-----") PEM="$LINE"; continue ;;
        "-----END CERTIFICATE-----") PEM="$PEM"$'\n'"$LINE" ;;
        *) if [ -n "$PEM" ]; then PEM="$PEM"$'\n'"$LINE"; fi; continue ;;
      esac
      SHA="$(printf '%s\n' "$PEM" | cert_sha1)"
      START="$(printf '%s\n' "$PEM" | cert_start)"
      PEM=""
      if printf '%s\n' "$VALID" | grep -qx "$SHA" && [ "${START:-0}" -gt "$BEST_START" ]; then BEST="$SHA"; BEST_START="$START"; fi
    done < <(security find-certificate -a -c "$KIND" -p 2>/dev/null || true)
    echo "$BEST"; return 0
  done
  echo "-"
}

# 서명된 앱에서 실제로 쓰인 인증서를 DER 파일로 꺼냄. 임시 서명이면 실패.
signed_cert() { # <앱> <저장할 폴더>
  codesign -d --extract-certificates="$2/cert" "$1" >/dev/null 2>&1 || return 1
  [ -s "$2/cert0" ]
}

# 화면에 보여 줄 서명 정보: 이름 (인증서 이름)
signed_summary() { # <앱>
  local T; T="$(mktemp -d)"
  if signed_cert "$1" "$T"; then
    echo "$(cert_owner -inform DER < "$T/cert0") ($(codesign -dvv "$1" 2>&1 | sed -n 's/^Authority=//p' | head -1))"
  else
    echo "임시(ad-hoc)"
  fi
  rm -rf "$T"
}
