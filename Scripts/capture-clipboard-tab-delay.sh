#!/bin/zsh
set -euo pipefail
umask 077

if (( $# > 1 )) || [[ ! "${1:-6}" =~ '^[1-6]$' ]]; then
  print -u2 -- "사용법: ${0:t} [10초 단위 수집 횟수 1~6, 기본 6]"
  exit 2
fi
chunks=${1:-6}

app_executable=/Applications/TidyTap.app/Contents/MacOS/TidyTap
app_pid=$(/bin/ps -ax -o pid= -o comm= | /usr/bin/awk -v path="$app_executable" '$2 == path && !found { print $1; found = 1 }')
if [[ -z "$app_pid" ]]; then
  print -u2 -- "응용 프로그램 폴더에 설치된 TidyTap을 먼저 실행해 주세요."
  exit 1
fi

log_root="$HOME/Library/Logs/TidyTap"
mkdir -p "$log_root"
capture_dir=$(mktemp -d "$log_root/tab-delay.XXXXXX")
started=$(/bin/date '+%Y-%m-%d %H:%M:%S')
print -- "수집 시작 ($(( chunks * 10 ))초). 지연이 나타날 때까지 클립보드 히스토리의 탭을 전환해 주세요."
print -- "저장 위치 $capture_dir"

for (( index = 1; index <= chunks; index++ )); do
  if ! /usr/bin/sample "$app_pid" 10 10 -file "$capture_dir/sample-$index.txt" >> "$capture_dir/sampling.log" 2>&1; then
    print -u2 -- "스택 수집이 중단됐습니다. $capture_dir/sampling.log 파일을 확인하세요."
    break
  fi
done

/usr/bin/log show --start "$started" --style compact \
  --predicate 'subsystem == "com.sharknia.TidyTap" AND category == "clipboard-performance"' \
  > "$capture_dir/clipboard-performance.log"
print -- "수집 종료. 저장 위치 $capture_dir"
