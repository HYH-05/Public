#!/usr/bin/env bash

# ! 중요 정보, 코드 요약 등
# @ 일반 정보(로직 설명)
# * 규칙, 정책 등
# // 폐기(미사용) 코드
# TODO: 해야할 일(작업 리스트)

# !
# ! .SYNOPSIS
# !     리눅스 서버의 핵심 시스템 상태, 보안, 로그를 종합적으로 점검하고,
# !     한눈에 보기 쉬운 요약 보고서를 생성합니다.
# !
# ! .DESCRIPTION
# !     1. 시스템 재부팅 여부, 부하, 디스크, 메모리 등 핵심 리소스 상태를 점검합니다.
# !     2. 실행 중인 프로세스 트리와 네트워크 포트 상태를 확인합니다.
# !     3. /tmp 디렉토리, 사용자 계정 등 기본적인 보안 항목을 점검합니다.
# !     4. 시스템 및 접속 로그에서 주요 오류나 경고, 비정상 접근 시도를 요약합니다.
# !
# ! .NOTES
# !     - [중요] 이 스크립트 파일을 저장할 때, 인코딩을 반드시 'UTF-8'로 지정해야
# !       리눅스 환경에서 한글이 깨지지 않고 정상적으로 실행됩니다.
# !     - [03] 원본 대비 변경점: /etc/shadow 해시값 마스킹 (AI 전송 대비)
# !     - [03] 주간 점검: 첫 번째 인자로 점검 기간(일)을 받는다. (기본 7)
# !       부하/메모리 이력, 커널/시스템 로그, 로그인 기록을 이 기간으로 제한한다.
# !     - [03] 마지막에 비교용 SNAPSHOT 블록을 출력한다. (compare.py가 지난 점검과 비교)
# !     - [03] 포트는 netstat 대신 ss(iproute2, 기본 설치), SSH 실패는 시도당 1건으로 센다.
# !       시간 동기화, inode, 실패한 서비스 항목 추가. /tmp 탐색에 /var/tmp, /dev/shm, 숨김 파일 포함.
# !

set -o pipefail
CHECK_ERRORS=0
export LC_ALL=C
export S_TIME_FORMAT=ISO
# 실패한 항목은 SNAPSHOT_FIELD_FAILED로 표시해 이전 값의 제거로 오인하지 않는다.

# 항목별로 실패를 기록하고 마지막 종료 코드에 반영한다.
query_failed() {
    CHECK_ERRORS=$((CHECK_ERRORS + 1))
    echo "[조회 실패] $*"
}

# sysstat 버전에 따라 열 위치가 달라지므로 헤더 이름으로 읽는다. 인자: 날짜, 열 이름(%memused, %swpused)
sar_pct() {
    awk -v day="$1" -v name="$2" -v warn=80 '
      $0 ~ name {for(i=1;i<=NF;i++) if($i==name) col=i; next}
      col && $1 ~ /^[0-9][0-9]:/ && $col ~ /^[0-9.]+$/ {
        v=$col+0; if(v<0 || v>100) exit 1
        sum+=v; count++; if(count==1 || v>max) {max=v; at=$1}
      }
      END {if(count) printf "  %s  평균 %.2f%% / 최대 %.2f%% (%s)%s\n", day,sum/count,max,at,(max>warn ? "  [경고 임계값 초과]" : ""); else exit 1}
    '
}

# ! --- [1. 기본 설정] ---

# @ 점검 기간(일)
CHECK_DAYS=${1:-7}
[[ $CHECK_DAYS =~ ^[0-9]+$ ]] || CHECK_DAYS=7
readonly CHECK_DAYS
# @ 두 번째·세 번째 인자: Ansible 서버 IP, Ansible 키 지문(공백 구분) (run.sh 가 넘긴다).
# @ SSH 접속 원본에서 이 IP 또는 이 키의 접속만 그대로 남기고 나머지는 접속지별 건수로 줄인다. (NAT 너머 서버는 IP가 다르게 보인다)
readonly ANSIBLE_IP=${2:-} ANSIBLE_KEYS=${3:-}
readonly SINCE="${CHECK_DAYS} days ago"

# @ 디스크 및 메모리 사용량 경고 임계값 (%)
readonly WARNING_THRESHOLD=80
readonly CRITICAL_THRESHOLD=90

# @ 색상 코드
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[0;33m'
readonly RED='\033[0;31m'
readonly NC='\033[0m' # No Color

# ! --- [2. 헬퍼 함수] ---

# @ 상태에 따라 색상을 반환하는 함수
get_color() {
    local value=$1
    if (( value >= CRITICAL_THRESHOLD )); then
        echo -en "${RED}"
    elif (( value >= WARNING_THRESHOLD )); then
        echo -en "${YELLOW}"
    else
        echo -en "${GREEN}"
    fi
}

print_header() {
    echo -e "\n${YELLOW}>> $1${NC}"
    echo "================================================="
}

# @ 점검 기간의 sar 일별 파일을 "날짜 파일경로"로 출력한다. (오래된 날부터, 오늘 포함)
# * 같은 일자 이름(saDD)의 지난달 파일이 남아 있을 수 있어 수정 시각으로 한 번 더 거른다.
sa_files() {
    local dir=/var/log/sa i day f
    [[ -d $dir ]] || dir=/var/log/sysstat
    for (( i = CHECK_DAYS; i >= 0; i-- )); do
        day=$(date -d "-${i} day" +%Y%m%d)
        f="$dir/sa$day"
        [[ -f $f ]] || f="$dir/sa${day:6:2}"
        [[ -f $f ]] || continue
        (( $(date +%s) - $(stat -c %Y "$f") < (CHECK_DAYS + 2) * 86400 )) || continue
        echo "$(date -d "$day" +%F) $f"
    done
}

# ! --- [3. 메인 실행부] ---

echo "================================================="
echo " 주간 시스템 상태 점검 보고서"
echo "================================================="
echo "보고서 생성 시각: $(date)"
echo "점검 기간: 최근 ${CHECK_DAYS}일 ($(date -d "$SINCE" '+%F %T') 부터)"

# ! --- 1. 시스템 기본 상태 및 리소스 ---
print_header "1. 시스템 기본 상태 및 리소스"

# @ 재부팅 여부 확인
echo "최근 재부팅 시각: $(uptime -s)"
echo "서버 가동 시간:   $(uptime -p)"
# @ 시간이 어긋나면 로그 기간 판단과 인증서 검증이 틀어진다.
# * timedatectl show 가 없는 구버전 systemd(CentOS 7)는 status 의 "synchronized" 줄을 읽는다.
ntp_sync=$(timedatectl show -p NTPSynchronized --value 2>/dev/null \
    || timedatectl status 2>/dev/null | awk -F': ' '/[Ss]ynchronized/ { print $2; exit }')
echo "시간 동기화(NTP): ${ntp_sync:-확인 불가}"
# @ 시간 오차: chrony 가 돌고 있으면 chronyc, 아니면 systemd-timesyncd 상태에서 읽는다.
if chrony_out=$(chronyc tracking 2>/dev/null); then
    echo "시간 오차(chrony): $(awk -F': ' '/^System time/ { print $2 }' <<< "$chrony_out") / 기준 $(awk -F': ' '/^Reference ID/ { print $2 }' <<< "$chrony_out")"
elif tsync_out=$(timedatectl timesync-status 2>/dev/null); then
    echo "시간 오차(timesyncd): $(awk -F': ' '/Offset:/ { print $2 }' <<< "$tsync_out") / 기준 $(awk -F': ' '/Server:/ { print $2 }' <<< "$tsync_out")"
else
    echo "시간 오차: 확인 불가 (chrony·timesyncd 응답 없음)"
fi

echo ""
echo "-------------------------------------------------"
echo ""

# @ Load Average 확인
echo "시스템 부하 평균:"
if command -v sar &> /dev/null; then
    # CPU 코어 수 확인
    core_count=$(nproc 2>/dev/null || grep -c ^processor /proc/cpuinfo)
    echo "  (CPU Cores: ${core_count})"
    echo ""
    echo "  [최신 값]"
    # @ sar -q (LC_ALL=C): $1 시각, $2 runq-sz, $3 plist-sz, $4 ldavg-1, $5 ldavg-5, $6 ldavg-15
    awk '{print "  현재 부하: 1분 " $1 " / 5분 " $2 " / 15분 " $3}' /proc/loadavg || query_failed '현재 부하 조회 실패'
    echo ""

    # @ 기간 내 일별 1분 부하: 평균 / 최대(발생 시각), 최대가 코어 수를 넘으면 표시
    echo "  [최근 ${CHECK_DAYS}일 일별 1분 부하 (평균 / 최대)]"
    load_history=$(sa_files | while read -r day f; do
        LC_ALL=C sar -q -f "$f" 2>/dev/null | awk -v day="$day" -v cores="$core_count" '
            $1 ~ /^[0-9][0-9]:/ && $4 ~ /^[0-9.]+$/ { if ($4 + 0 > max) { max = $4 + 0; at = $1 } }
            $1 == "Average:" { avg = $4 }
            END { if (avg != "") printf "  %s  평균 %s / 최대 %s (%s)%s\n", day, avg, max, at, (max > cores ? "  [코어 수 초과]" : "") }'
    done)
    echo "${load_history:-  (기간 내 sar 기록 없음: sysstat 수집 $(systemctl is-enabled sysstat 2>/dev/null || echo 미설치))}"
else
    echo "/bin/sar가 없습니다.(uptime 사용)"
    uptime | awk -F'load average: ' '{print "  " $2}'
fi

echo ""
echo "-------------------------------------------------"
echo ""

# @ 메모리 사용량 확인
echo "메모리 사용량:"
# 현재 사용률은 이력 수집 여부와 무관하게 /proc에서 계산한다.
if mem_usage_percent=$(awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2; found=1} END {if(t>0 && found) printf "%.0f",100*(t-a)/t; else exit 1}' /proc/meminfo); then
    echo "  현재 메모리 사용률 (MemAvailable 기준): ${mem_usage_percent}%"
else
    query_failed "현재 메모리 사용률 조회 불가"
fi
echo ""
echo "  [최근 ${CHECK_DAYS}일 일별 메모리 사용률 %memused (평균 / 최대)]"
if command -v sar >/dev/null; then
    history_count=0
    while read -r day f; do
        history_count=$((history_count + 1))
        if ! LC_ALL=C sar -r -f "$f" | sar_pct "$day" %memused; then
            query_failed "$day 메모리 이력 파싱 실패"
        fi
    done < <(sa_files)
    (( history_count > 0 )) || query_failed "기간 내 sar 메모리 기록 없음"
else
    query_failed "sar 미설치: 메모리 이력 확인 불가"
fi

# @ 스왑: 메모리가 모자라면 쓰기 시작한다. 현재값과 sar 일별 %swpused (Windows 판의 페이지 파일·커밋 사용률에 대응)
echo ""
read -r swap_total swap_free < <(awk '/^SwapTotal:/ {t=$2} /^SwapFree:/ {f=$2} END {print t+0, f+0}' /proc/meminfo)
if (( swap_total == 0 )); then
    echo "  스왑: 없음"
else
    awk -v t="$swap_total" -v f="$swap_free" 'BEGIN { printf "  현재 스왑 사용률: %.0f%% (사용 %.1fGB / 전체 %.1fGB)\n", 100*(t-f)/t, (t-f)/1048576, t/1048576 }'
    echo "  [최근 ${CHECK_DAYS}일 일별 스왑 사용률 %swpused (평균 / 최대)]"
    if command -v sar >/dev/null; then
        while read -r day f; do
            LC_ALL=C sar -S -f "$f" 2>/dev/null | sar_pct "$day" %swpused || query_failed "$day 스왑 이력 파싱 실패"
        done < <(sa_files)
    else
        echo "  (sar 미설치: 스왑 이력 확인 불가)"
    fi
fi

echo ""
echo "-------------------------------------------------"
echo ""

# @ 디스크 사용량 확인
echo "디스크 사용량:"
# @ -P: 장치 이름이 길어도 한 줄로 출력 (컬럼 어긋남 방지)
df -hPT | head -n 1 # @ 헤더 출력
df -hPT | grep -vE '^Filesystem|tmpfs|cdrom' | while read -r line; do
    usage_percent=$(echo "$line" | awk '{print $6}' | tr -d '%')
    color=$(get_color "$usage_percent")
    echo -e "${color}${line}${NC}"
done

# @ 디스크 여유가 있어도 inode가 차면 파일을 만들 수 없다.
echo "inode 사용률 (${WARNING_THRESHOLD}% 이상):"
inode_high=$(df -iP -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | awk -v warn="$WARNING_THRESHOLD" 'NR > 1 && $5 + 0 >= warn')
echo "${inode_high:-  (해당 없음)}"
echo ""

# ! --- 2. 프로세스 및 네트워크 상태 ---
print_header "2. 프로세스 및 네트워크 상태"

# @ 총 프로세스 개수 확인
total_processes=$(ps -e --no-headers | wc -l)
echo "총 프로세스 개수: $total_processes"
echo ""

# @ 전체 프로세스 트리 확인
echo "프로세스 트리 (부모-자식 관계):"
pstree -s
echo ""
echo "-------------------------------------------------"
echo ""

# @ 리스닝 포트 확인
echo "연결 대기중인 네트워크 포트 (TCP/UDP):"
# @ iproute2(기본 설치). net-tools(netstat)는 최신 배포판 기본 설치에 없다.
# * 터미널이 아니면 ss가 줄 끝을 공백으로 길게 채우므로 지운다. (AI 입력 분량 절약)
# * 워커 프로세스가 많으면 users:((...)) 가 수천 자가 되므로 프로세스 이름(중복 제거)과 건수로 줄인다.
ss -tulnp | awk '{
    sub(/[[:space:]]+$/, "")
    if (match($0, /users:\(\(.*\)\)/)) {
        head = substr($0, 1, RSTART - 1)
        n = split(substr($0, RSTART, RLENGTH), part, "\"")
        names = ""; cnt = 0; split("", seen)
        for (i = 2; i <= n; i += 2) {
            cnt++
            if (!(part[i] in seen)) { seen[part[i]]; names = names (names == "" ? "" : ",") part[i] }
        }
        $0 = head names " (" cnt "건)"
    }
    print
}'

# @ 죽어 있는 서비스는 리소스 지표로 드러나지 않는다.
echo "실패한 서비스 (systemctl --failed):"
if failed_units=$(systemctl --failed --no-legend --no-pager 2>/dev/null); then
    echo "${failed_units:-  (없음)}"
else
    query_failed "실패 서비스 목록 조회 불가"
fi
echo ""

# ! --- 3. 보안 및 이상 징후 점검 ---
print_header "3. 보안 및 이상 징후 점검"

# @ 임시 디렉토리 내 파일 확인 (숨김 파일, 하위 3단계, 메모리 tmp 포함)
# * 악성 파일이 자주 숨는 위치. 많을 때는 최근 수정 순으로 TMP_SHOW건만 보이고 총 건수를 함께 낸다.
TMP_SHOW=300
echo "임시 디렉토리 내 파일 (/tmp /var/tmp /dev/shm, 하위 3단계, 최근 수정 순):"
file_list_tmp=$(find /tmp /var/tmp /dev/shm -xdev -maxdepth 3 -type f \
    -printf '%TY-%Tm-%Td %TH:%TM  %u:%g  %m  %10s  %p\n' 2>/dev/null | sort -r)
if [[ -n "$file_list_tmp" ]]; then
    tmp_total=$(wc -l <<< "$file_list_tmp")
    echo "  총 ${tmp_total}건$( (( tmp_total > TMP_SHOW )) && echo ", 최근 ${TMP_SHOW}건만 표시")"
    head -n "$TMP_SHOW" <<< "$file_list_tmp"
else
    echo "(발견된 파일 없음)"
fi

echo ""
echo "-------------------------------------------------"
echo ""

# @ /tmp 파일을 사용 중인 프로세스 확인
echo "/tmp 디렉토리 파일을 사용중인 프로세스:"
if command -v lsof &> /dev/null; then
  lsof_output=$(timeout 30 lsof +D /tmp/ 2>/dev/null); lsof_rc=$? # @ 파일이 많으면 재귀 탐색이 오래 걸려 제한
  if (( lsof_rc > 1 )); then
      query_failed "lsof 실행 실패 또는 시간 초과 (rc=$lsof_rc)"
  elif [[ -n "$lsof_output" ]]; then
      echo "$lsof_output"
  else
      echo "(발견된 프로세스 없음)"
  fi
elif command -v fuser &> /dev/null; then
  fuser_output=$(fuser -v /tmp/* 2>/dev/null)
  if [[ -n "$fuser_output" ]]; then
      echo "$fuser_output"
  else
      echo "(발견된 프로세스 없음)"
  fi
else
  echo "  (lsof 또는 fuser 명령어가 없어 확인 불가)"
fi

echo ""
echo "-------------------------------------------------"
echo ""

# @ 사용자 계정 확인
echo "의심스러운 시스템 계정 확인 (로그인 셸 소유):"
suspicious_system_accounts=$(awk -F: '($3 < 1000 && $3 != 0) && ($7 ~ /\/bin\/(bash|sh|zsh|csh|ksh|tcsh)$/) {print}' /etc/passwd)
if [[ -n "$suspicious_system_accounts" ]]; then
    echo -e "${RED}[경고] UID 1000 미만의 시스템 계정 중 로그인 셸을 가진 계정이 발견되었습니다. (정밀 점검 필요)${NC}"
    echo "$suspicious_system_accounts"
else
    echo -e "${GREEN}(시스템 계정 중 로그인 셸을 가진 의심스러운 계정 없음)${NC}"
fi
echo ""
echo "-------------------------------------------------"
echo ""

echo "사용자 계정 확인 (UID >= 1000):"
awk -F: '($3 >= 1000) {print}' /etc/passwd

echo ""
echo "-------------------------------------------------"
echo ""

echo "사용자 그룹 확인 (GID >= 1000):"
awk -F: '($3 >= 1000) {print}' /etc/group

echo ""
echo "-------------------------------------------------"
echo ""

echo "암호화된 패스워드 확인 (UID >= 1000 사용자):"
# @ 해시값은 외부(AI)로 전송되므로 알고리즘 ID만 남기고 마스킹한다. (!, *, 빈 값 등 잠금 상태는 유지)
awk -F: 'NR==FNR { if ($3 >= 1000) users[$1]; next } ($1 in users) { print }' /etc/passwd /etc/shadow \
    | sed -E 's/^([^:]*):(!*)\$([^$:]+)\$[^:]*:/\1:\2$\3$<masked>:/'
echo ""
echo "-------------------------------------------------"
echo ""

# @ 보안 업데이트: 마지막 패키지 갱신 시각과 최근 갱신 패키지. (Windows 판의 마지막 업데이트 설치일에 대응)
# * 기존 기록만 읽는다: Debian 계열은 dpkg 로그(회전본 포함), RHEL 계열은 rpm 설치 시각(설치·갱신 구분 없음).
echo "보안 업데이트 (패키지 갱신 기록):"
if command -v dpkg >/dev/null; then
    upgrades=$(zcat -f /var/log/dpkg.log* 2>/dev/null | awk '$3 == "upgrade" { print $1, $2, $4, $6 }' | sort)
    if [[ -n $upgrades ]]; then
        last_day=$(tail -n 1 <<< "$upgrades" | cut -d' ' -f1)
        echo "  마지막 패키지 갱신: $last_day ($(( ($(date +%s) - $(date -d "$last_day" +%s)) / 86400 ))일 전), 그날 $(grep -c "^$last_day " <<< "$upgrades")개"
        echo "  [최근 갱신 10건]"
        tail -n 10 <<< "$upgrades" | sed 's/^/  /'
    else
        echo "  dpkg 로그에 갱신 기록 없음 (로그 보존 기간 안에 갱신하지 않음)"
    fi
elif command -v rpm >/dev/null; then
    # * head 가 먼저 끝나면 rpm 이 SIGPIPE 로 실패 코드를 내므로(pipefail) 목록은 결과 유무로 판단한다.
    rpm_last=$(rpm -qa --last 2>/dev/null | head -n 10)
    if [[ -n $rpm_last ]]; then
        last_ts=$(head -n 1 <<< "$rpm_last" | sed -E 's/^[^ ]+ +//')
        echo "  마지막 패키지 설치·갱신: $last_ts ($(( ($(date +%s) - $(date -d "$last_ts" +%s)) / 86400 ))일 전)"
        # * 같은 날 여러 커널이 설치되면 설치 시각 순서가 의미 없어 버전 순으로 고른다.
        echo "  설치된 최신 커널: $(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH} (설치 %{INSTALLTIME:date})\n' kernel kernel-core 2>/dev/null | grep -v 'not installed' | sort -V | tail -n 1) / 실행 중: $(uname -r)"
        echo "  [최근 설치·갱신 10건]"
        sed -E 's/ +/ /; s/^/  /' <<< "$rpm_last"
    else
        query_failed "rpm 설치 기록 조회 실패"
    fi
else
    echo "  패키지 관리자(dpkg/rpm) 없음: 확인 불가"
fi
echo ""


# ! --- 4. 로그 및 이벤트 분석 ---
print_header "4. 로그 및 이벤트 분석"

# @ 커널 메시지 확인 (하드웨어 오류 등)
# * journalctl -k 는 현재 부팅 이후만 보이므로 _TRANSPORT=kernel 로 기간 전체를 본다.
echo "최근 ${CHECK_DAYS}일 커널 경고 이상 메시지 (최근 100건):"
[[ -d /var/log/journal ]] || echo "  (journal 휘발성 저장: 마지막 재부팅 이전 로그 없음)"
if command -v journalctl &> /dev/null; then
    journalctl _TRANSPORT=kernel -p warning --since "$SINCE" --no-pager -o short-iso 2>/dev/null | tail -n 100 || query_failed "커널 로그 조회 실패"
else
    echo "  (journalctl 없음: 기간 제한 없이 dmesg 마지막 100건)"
    dmesg -T 2>/dev/null | tail -n 100
fi

echo ""
echo "-------------------------------------------------"
echo ""

# @ 시스템 로그 내 주요 오류 확인
# @ 기간이 길어 원문만으로는 분량이 넘치므로, 같은 메시지를 묶은 요약과 최근 원문을 함께 낸다.
if ! system_errors=$(journalctl -p emerg..err --since "$SINCE" --no-pager -o short-iso 2>/dev/null); then
    query_failed "시스템 오류 로그 조회 실패"
    system_errors="(조회 실패)"
fi
echo "최근 ${CHECK_DAYS}일 시스템 오류 이상 로그 요약 (같은 메시지 묶음, 숫자는 #, 많은 순 50종):"
if command -v journalctl &> /dev/null; then
    printf '%s\n' "$system_errors" \
        | grep -v '^-- ' | cut -d' ' -f3- | sed -E 's/[0-9]+/#/g' | sort | uniq -c | sort -rn | head -n 50
    echo ""
    echo "최근 ${CHECK_DAYS}일 시스템 오류 이상 로그 원문 (최근 50건):"
    printf '%s\n' "$system_errors" | tail -n 50
else
    echo "  (journalctl 없음: 기간 제한 없이 /var/log/messages 마지막 100건)"
    grep -i "error\|warn\|fail" /var/log/messages | tail -n 100
fi

echo ""
echo "-------------------------------------------------"
echo ""

# @ 기간 내 로그인 기록 확인
echo "최근 ${CHECK_DAYS}일 성공한 로그인:"
if command -v last &> /dev/null; then
    # * CentOS 7(util-linux 2.23)의 last 는 -s 를 지원하지 않아 기간 필터 없이 읽는다.
    if ! last_out=$(last -i -s "-${CHECK_DAYS}days" 2>/dev/null); then
        echo "  (last -s 미지원: 기간 필터 없이 전체 기록 기준)"
        last_out=$(last -i 2>/dev/null)
    fi
    # @ 자동화(Ansible 등) 접속이 최근 목록을 채워 다른 접속이 가려지지 않도록 계정·접속지별 건수를 먼저 낸다.
    echo "  [계정 / 접속지별 건수]"
    awk 'NF >= 3 && $1 != "reboot" && $1 != "wtmp" { print "  " $1, $3 }' <<< "$last_out" | sort | uniq -c | sort -rn
    echo "  [최근 50건]"
    head -n 50 <<< "$last_out"
else
    echo "  (last 명령어 없음)"
fi
echo ""

# @ 기간 내 SSH 로그인 실패 건수 (OpenSSH 9.8 이후는 sshd-session 프로세스가 기록)
# * 시도 1회당 1건: 없는 계정은 "Invalid user", 있는 계정은 "Failed password"로 센다.
# *   ("Failed password for invalid user"와 PAM "authentication failure"는 같은 시도의 중복 줄이라 제외)
ssh_log=$(journalctl --since "$SINCE" --no-pager -o cat _COMM=sshd _COMM=sshd-session 2>/dev/null)
ssh_rc=$?
if (( ssh_rc != 0 )); then query_failed "SSH 로그 조회 실패"; fi
ssh_invalid=$(grep -c 'Invalid user' <<< "$ssh_log" || true)
ssh_badpw=$(grep 'Failed password for ' <<< "$ssh_log" | grep -vc 'invalid user' || true)
ssh_fail=$(( ssh_invalid + ssh_badpw ))
if (( ssh_rc == 0 )); then
    echo "최근 ${CHECK_DAYS}일 SSH 로그인 실패 건수: ${ssh_fail} (없는 계정 ${ssh_invalid}, 비밀번호 틀림 ${ssh_badpw})"
else
    ssh_fail=unknown
    echo "SSH 로그인 실패 건수: 확인 불가"
fi
echo ""

# ! --- 5. 하드웨어 상태 ---
# @ 수정 가능한 하드웨어 오류는 추세가 중요해 점검 기간과 별도로 90일을 본다.
print_header "5. 하드웨어 상태"
readonly HW_DAYS=90
hw_err_count=""
virt=$(systemd-detect-virt 2>/dev/null)
echo "장비: $(cat /sys/class/dmi/id/sys_vendor 2>/dev/null) / $(cat /sys/class/dmi/id/product_name 2>/dev/null)"
echo "BIOS: $(cat /sys/class/dmi/id/bios_version 2>/dev/null) ($(cat /sys/class/dmi/id/bios_date 2>/dev/null))"
if [[ -n $virt && $virt != none ]]; then
    echo "가상 머신: 예 ($virt, 하드웨어 항목 해당 없음)"
    hw_err_count=0
else
    echo "가상 머신: 아니오 (물리 장비)"
    echo ""

    # @ EDAC: 메모리 컨트롤러가 집계한 ECC 오류 (부팅 이후 누적). 오류가 있는 DIMM만 따로 낸다.
    echo "메모리 ECC 오류 (EDAC, 부팅 이후 누적):"
    mcs=(/sys/devices/system/edac/mc/mc[0-9]*)
    if [[ -d ${mcs[0]} ]]; then
        for mc in "${mcs[@]}"; do
            echo "  $(basename "$mc"): 수정 $(cat "$mc/ce_count") / 수정 불가 $(cat "$mc/ue_count")"
            for d in "$mc"/dimm* "$mc"/rank*; do
                [[ -f $d/dimm_ce_count ]] || continue
                ce=$(cat "$d/dimm_ce_count"); ue=$(cat "$d/dimm_ue_count")
                (( ce + ue > 0 )) && echo "    $(cat "$d/dimm_label" 2>/dev/null || basename "$d"): 수정 $ce / 수정 불가 $ue"
            done
        done
    else
        echo "  EDAC 미로드: 메모리 ECC 오류 확인 불가 (ECC 미지원 보드일 수 있음)"
    fi
    echo ""

    # @ 커널이 남긴 하드웨어 오류: 메모리(EDAC/MCE), 디스크 I/O, ATA/NVMe 오류, md 어레이 이상
    echo "커널 하드웨어 오류 메시지 (최근 ${HW_DAYS}일):"
    # * RAID 드라이버(megaraid_sas, mpt3sas, aacraid, hpsa, smartpqi)는 부팅 정보 메시지가 많아 오류성 단어가 있는 줄만 본다.
    hw_pattern='EDAC.* (CE|UE) |Hardware Error|mce: |Machine check|I/O error|Medium Error|critical medium error|ata[0-9.]+: (exception|failed command|error)|nvme.*(timeout|I/O error|resetting)|md/raid.*(fail|degraded)|blk_update_request|(megaraid_sas|mpt[23]sas|aacraid|hpsa|smartpqi).*([Ee]rror|ERROR|[Ff]ail|FAIL|[Ff]ault|FAULT|timeout|reset|abort|degrad|[Oo]ffline|OFFLINE)'
    if hw_log=$(journalctl _TRANSPORT=kernel --since "${HW_DAYS} days ago" --no-pager -o short-iso 2>/dev/null); then
        hw_lines=$(grep -E "$hw_pattern" <<< "$hw_log")
        since_iso=$(date -d "$SINCE" +%Y-%m-%dT%H:%M:%S)
        hw_err_count=$(awk -v s="$since_iso" 'NF && $1 >= s' <<< "$hw_lines" | wc -l)
        echo "  ${HW_DAYS}일 합계 $(grep -c . <<< "$hw_lines")건 / 점검 기간(${CHECK_DAYS}일) ${hw_err_count}건"
        if [[ -n $hw_lines ]]; then
            echo "  [유형별 건수, 숫자는 #]"
            cut -d' ' -f3- <<< "$hw_lines" | sed -E 's/[0-9]+/#/g' | sort | uniq -c | sort -rn | head -n 15
            echo "  [월별 건수]"
            cut -c1-7 <<< "$hw_lines" | uniq -c
            echo "  [최근 10건]"
            tail -n 10 <<< "$hw_lines"
        fi
    else
        query_failed "커널 하드웨어 로그 조회 실패"
    fi
    echo ""

    echo "소프트웨어 RAID (/proc/mdstat):"
    if grep -q '^md' /proc/mdstat 2>/dev/null; then
        grep -A1 '^md' /proc/mdstat | grep -v '^--'
        grep -E 'recovery|resync|reshape' /proc/mdstat
        echo "  디스크가 빠진 어레이: $(grep -cE '\[[U_]*_[U_]*\]' /proc/mdstat)개"
    else
        echo "  없음"
    fi
    echo ""

    # @ 하드웨어 RAID 컨트롤러는 제조사 도구가 있어야 상태를 읽는다. 없으면 확인 불가로 남긴다.
    echo "하드웨어 RAID 컨트롤러:"
    raid_ctrl=$(lspci 2>/dev/null | grep -iE 'raid|sas|megaraid' | grep -v 'Volume Management Device')
    if [[ -z $raid_ctrl ]]; then
        echo "  없음"
    else
        # @ 컨트롤러별 커널 드라이버 이름을 함께 낸다. (드라이버로 제조사 계열을 구분한다)
        while read -r slot rest; do
            echo "  $slot $rest (드라이버: $(lspci -k -s "$slot" 2>/dev/null | awk -F': ' '/Kernel driver in use/ {print $2}'))"
        done <<< "$raid_ctrl"
        raid_tool=""
        for t in storcli64 storcli perccli64 perccli arcconf ssacli; do command -v "$t" >/dev/null && { raid_tool=$t; break; }; done
        case $raid_tool in
            storcli*|perccli*)
                # * 표의 데이터 줄만 남긴다: 컨트롤러 이름, 가상 디스크(DG/VD), 물리 디스크(EID:Slt), 인클로저, 배터리·CacheVault
                timeout 60 "$raid_tool" /call show 2>/dev/null | grep -E '^(Controller|Product Name) = |^[0-9]+/[0-9]+ +RAID|^[0-9]+:[0-9]+ +[0-9]+ +[^ ]+|^[0-9]+ +[A-Za-z]+ +[0-9]+ +[0-9]+ ' | head -n 60 | sed 's/^/  /'
                { timeout 30 "$raid_tool" /call/bbu show; timeout 30 "$raid_tool" /call/cv show; } 2>/dev/null \
                    | grep -E 'absent|Optimal|Degraded|Failed|Charging|Learn|Missing|Bad|Replace' | grep -vE '^(Status|Description) = ' | head -n 10 | sed 's/^/  배터리\/CV: /' ;;
            arcconf) timeout 60 arcconf getconfig 1 AD 2>/dev/null | grep -iE 'Controller Status|Status of logical|Defunct|Degraded|Battery|Failed' | head -n 30 ;;
            ssacli) timeout 60 ssacli ctrl all show status 2>/dev/null | head -n 30 ;;
            *) echo "  관리 도구(storcli/perccli/arcconf/ssacli) 없음: 컨트롤러·개별 디스크·배터리 상태 확인 불가" ;;
        esac
    fi
    echo ""

    # @ SMART: 전체 판정과 수명 관련 값만 낸다. RAID 컨트롤러 뒤의 디스크는 미지원으로 나올 수 있다.
    echo "디스크 SMART:"
    if command -v smartctl >/dev/null; then
        # 장치 1개의 판정·모델·수명 값을 한 줄로 낸다. 인자: 표시 이름, smartctl 인자...
        smart_line() {
            local label=$1 out model health attrs; shift
            out=$(timeout 30 smartctl -H -i -A "$@" 2>/dev/null)
            model=$(grep -m1 -E '^(Device Model|Model Number|Product):' <<< "$out" | cut -d: -f2- | xargs)
            health=$(grep -m1 -E 'overall-health|SMART Health Status' <<< "$out" | cut -d: -f2- | xargs)
            attrs=$(awk '$1 ~ /^(5|187|197|198)$/ { printf "%s=%s ", $2, $10 }
                /^(Critical Warning|Media and Data Integrity Errors|Percentage Used|Elements in grown defect list):/ { split($0, a, ":"); gsub(/^ +/, "", a[2]); printf "%s=%s ", a[1], a[2] }' <<< "$out")
            echo "  $label ${model:-모델 확인 불가}: ${health:-판정 없음(미지원)} ${attrs}"
        }
        while read -r dev _ dtype _; do
            [[ $dev == /dev/* ]] || continue
            # * --scan 은 SATA 디스크도 scsi 로 알려 줘 판정이 빠진다. 자동 감지를 먼저 쓰고 안 되면 scan 유형으로 다시 읽는다.
            if timeout 30 smartctl -H "$dev" 2>/dev/null | grep -qE 'overall-health|SMART Health Status'; then
                smart_line "$dev" "$dev"
            else
                smart_line "$dev ($dtype)" -d "$dtype" "$dev"
            fi
        done < <(smartctl --scan 2>/dev/null)
        # @ Adaptec(aacraid)은 실제 디스크를 숨기고 논리 볼륨만 보인다. /proc/scsi/scsi 의 채널 1 항목이 실제 디스크다.
        for h in /sys/class/scsi_host/host*; do
            [[ $(cat "$h/proc_name" 2>/dev/null) == aacraid ]] || continue
            hn=${h##*host}; vdev=""
            for b in /sys/block/sd*; do [[ $(readlink -f "$b/device") == */host$hn/* ]] && { vdev=/dev/${b##*/}; break; }; done
            [[ -n $vdev ]] || continue
            while read -r id; do
                smart_line "aacraid 실제 디스크 $hn:0:$id" -d "aacraid,$hn,0,$id" "$vdev"
            done < <(awk -v hn="scsi$hn" '/^Host:/ { h = $2; c = $4 + 0; id = $6 + 0 } /Vendor:/ && h == hn && c == 1 { print id }' /proc/scsi/scsi)
        done
    else
        echo "  smartctl 미설치: 디스크 상태 확인 불가"
    fi
fi
echo ""

# ! --- 6. 운영 상태 추가 점검 ---
# * Windows 판과 같은 항목을 같은 순서로 본다: 재부팅 필요, NIC 오류, 자동 실행, 감사 정책, 계정·그룹 변경
# * 서버에 새 로그를 남기지 않는 조회만 쓴다.
print_header "6. 운영 상태 추가 점검"

# @ 재부팅 필요: Debian 계열은 패키지가 남기는 표식 파일, RHEL 계열은 needs-restarting 판정을 쓴다.
reboot_req=""
if [[ -e /var/run/reboot-required ]]; then
    reboot_req=yes
    echo "재부팅 필요: 예 (/var/run/reboot-required)"
    [[ -s /var/run/reboot-required.pkgs ]] && echo "  원인 패키지: $(sort -u /var/run/reboot-required.pkgs | tr '\n' ' ')"
elif command -v dpkg >/dev/null; then
    reboot_req=no
    echo "재부팅 필요: 아니오"
elif command -v needs-restarting >/dev/null; then
    timeout 60 needs-restarting -r >/dev/null 2>&1
    case $? in
        0) reboot_req=no; echo "재부팅 필요: 아니오" ;;
        1) reboot_req=yes; echo "재부팅 필요: 예 (needs-restarting -r: 커널·핵심 라이브러리 갱신)" ;;
        *) query_failed "needs-restarting 실행 실패" ;;
    esac
else
    echo "재부팅 필요: 확인 불가 (needs-restarting 없음)"
fi
echo ""

# @ NIC 오류: 커널 통계(sysfs)라 배포판·도구와 무관하다. 장치가 있는 인터페이스만 보고 lo·브리지·veth 는 뺀다.
echo "네트워크 인터페이스 오류 (부팅 이후 누적):"
nic_err=0
for n in /sys/class/net/*; do
    [[ -e $n/device ]] || continue
    s=$n/statistics
    rx_e=$(cat "$s/rx_errors"); tx_e=$(cat "$s/tx_errors"); crc=$(cat "$s/rx_crc_errors" 2>/dev/null)
    echo "  ${n##*/} 상태 $(cat "$n/operstate") 속도 $(cat "$n/speed" 2>/dev/null || echo ?)Mb/s 수신오류 $rx_e 송신오류 $tx_e CRC ${crc:-?} 수신버림 $(cat "$s/rx_dropped") 송신버림 $(cat "$s/tx_dropped")"
    nic_err=$((nic_err + rx_e + tx_e))
done
echo ""

# @ 자동 실행: 부팅·주기 실행 경로의 항목. 지난 점검과 비교해 새로 생긴 것을 찾는다. (Windows 판은 autorunsc)
# * cron 명령 인자에 비밀값이 있을 수 있어 원문 대신 실행 파일 이름과 파일 해시만 낸다.
echo "자동 실행 항목:"
autorun_snap=()
if units=$(systemctl list-unit-files --state=enabled --type=service,timer --no-legend --no-pager 2>/dev/null); then
    units=$(awk 'NF { print $1 }' <<< "$units")
    echo "  systemd 활성 서비스·타이머 $(grep -c . <<< "$units")개: $(tr '\n' ' ' <<< "$units")" | fold -s -w 200
    while read -r u; do [[ -n $u ]] && autorun_snap+=("autorun unit $u"); done <<< "$units"
else
    query_failed "systemd 유닛 목록 조회 실패"
    autorun_snap+=("SNAPSHOT_FIELD_FAILED autorun")
fi
for f in /etc/crontab /etc/cron.d/* /var/spool/cron/* /var/spool/cron/crontabs/*; do
    [[ -f $f ]] || continue
    # * /etc 쪽 crontab 은 일정 다음에 사용자 필드가 하나 더 있다.
    # * 명령 부분의 절대 경로(실행 파일·스크립트)를 뽑는다. 리다이렉트 대상은 빼고, 없으면 첫 단어를 쓴다.
    sys=0; [[ $f == /etc/* ]] && sys=1
    progs=$(awk -v sys="$sys" '!/^[[:space:]]*(#|$)/ && !/^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=/ {
        n = ($1 ~ /^@/ ? 1 : 5) + sys; k = 0
        for (i = n + 1; i <= NF && k < 3; i++) if ($i ~ /^\/[^ ]/ && $i != "/dev/null" && $(i - 1) !~ />$/) { p = $i; gsub(/[;|&)]+$/, "", p); print p; k++ }
        if (!k) print $(n + 1) }' "$f" | sort -u | tr '\n' ' ')
    hash=$(sha256sum < "$f" | cut -c1-12)
    echo "  cron $f (해시 $hash): ${progs:-(활성 줄 없음)}"
    autorun_snap+=("autorun cron $f $hash")
done
for f in /etc/cron.hourly/* /etc/cron.daily/* /etc/cron.weekly/* /etc/cron.monthly/*; do
    [[ -f $f ]] && autorun_snap+=("autorun cron-script $f")
done
echo "  cron 주기 스크립트(/etc/cron.hourly·daily·weekly·monthly): $(printf '%s\n' "${autorun_snap[@]}" | grep -c ' cron-script ')개"
echo ""

# @ 감사 정책: 로그인·계정 변경 기록이 남는 전제다. 꺼져 있으면 아래 변경 기록이 비어도 근거가 되지 못한다.
echo "감사(audit) 상태:"
if systemctl list-unit-files auditd.service --no-legend 2>/dev/null | grep -q auditd; then
    audit_svc=$(systemctl is-active auditd 2>/dev/null)
else
    audit_svc=미설치
fi
audit_snap=("audit auditd $audit_svc")
# * RHEL 10 계열은 auditctl 이 audit-rules 패키지로 분리돼 auditd 만 있을 수 있다.
if command -v auditctl >/dev/null; then
    if audit_st=$(auditctl -s 2>/dev/null); then
        audit_on=$(awk '$1 == "enabled" { print $2 }' <<< "$audit_st")
        audit_rules=$(auditctl -l 2>/dev/null | grep -vc '^No rules')
        echo "  auditd $audit_svc / 커널 감사 활성 ${audit_on:-?} / 유실 $(awk '$1 == "lost" { print $2 }' <<< "$audit_st") / 규칙 ${audit_rules}개"
        audit_snap+=("audit enabled ${audit_on:-?}" "audit rules $audit_rules")
    else
        query_failed "auditctl 상태 조회 실패"
        audit_snap=("SNAPSHOT_FIELD_FAILED audit")
    fi
else
    echo "  auditd $audit_svc / auditctl 없음: 커널 감사 활성 여부·규칙 확인 불가"
fi
echo ""

# @ 설정 변경 감사 기록: setup_tools.yml 이 배포한 auditd 규칙(키 ai_*)에 걸린 변경. 누가(auid) 무엇으로(exe) 어떤 파일을 바꿨는지 낸다.
# * 규칙을 올릴 때(부팅 포함) auditctl 이 남기는 기록은 변경이 아니므로 뺀다.
echo "최근 ${CHECK_DAYS}일 설정 변경 감사 기록 (auditd 규칙 ai_account·ai_priv·ai_ssh·ai_autorun):"
cfg_chg=""
ai_rules=$(auditctl -l 2>/dev/null | grep -c -- '-k ai_')
if [[ $audit_svc != active ]] || ! command -v ausearch >/dev/null; then
    echo "  auditd 비활성 또는 미설치: 확인 불가"
elif (( ai_rules == 0 )); then
    echo "  감사 규칙(ai_*) 없음: 확인 불가 (setup_tools.yml 로 배포)"
else
    cfg_log=$(for k in ai_account ai_priv ai_ssh ai_autorun; do
        # * -ts 날짜는 로캘 형식(%x, C 로캘은 연도 두 자리)만 받는다.
        # * 표준 입력이 터미널이 아니면 ausearch 는 표준 입력을 읽으므로 --input-logs 로 감사 로그를 지정한다.
        ausearch --input-logs -i -k "$k" -ts "$(date -d "$SINCE" +%x)" "$(date -d "$SINCE" +%T)" 2>/dev/null | awk -v k="$k" '
            function out() { if (t != "" && exe !~ /\/auditctl$/) print t, k, (name == "" ? "-" : name), exe, auid; t = name = exe = auid = "" }
            /^----/ { out(); next }
            /^type=PATH/ && name == "" && !/nametype=PARENT/ { for (i = 1; i <= NF; i++) if ($i ~ /^name=/ && $i != "name=(null)") name = substr($i, 6) }
            /^type=SYSCALL/ {
                if (match($0, /msg=audit\([^)]*\)/)) { d = substr($0, RSTART + 10, 17); t = "20" substr(d, 7, 2) "-" substr(d, 1, 2) "-" substr(d, 4, 2) " " substr(d, 10, 8) }
                for (i = 1; i <= NF; i++) { if ($i ~ /^exe=/) exe = $i; if ($i ~ /^auid=/) auid = $i }
            }
            END { out() }'
    done | sort)
    cfg_chg=$(grep -c . <<< "$cfg_log")
    echo "  ${cfg_chg}건 (규칙 ${ai_rules}개)"
    [[ -n $cfg_log ]] && tail -n 30 <<< "$cfg_log" | sed 's/^/  /'
fi
echo ""

# @ 계정·그룹 변경: 계정 관리 명령이 journal 에 남긴 기록. auth.log·secure 를 따로 읽지 않아 배포판과 무관하다.
echo "최근 ${CHECK_DAYS}일 계정·그룹 변경 기록 (useradd·usermod·userdel·groupadd·groupmod·groupdel·gpasswd·passwd·chpasswd·chage):"
acct_chg=""
if acct_log=$(journalctl --since "$SINCE" --no-pager -o short-iso _COMM=useradd _COMM=usermod _COMM=userdel \
        _COMM=groupadd _COMM=groupmod _COMM=groupdel _COMM=gpasswd _COMM=passwd _COMM=chpasswd _COMM=chage 2>/dev/null); then
    acct_log=$(grep -v '^-- ' <<< "$acct_log")
    acct_chg=$(grep -c . <<< "$acct_log")
    echo "  ${acct_chg}건"
    [[ -n $acct_log ]] && tail -n 30 <<< "$acct_log" | sed 's/^/  /'
else
    query_failed "계정 변경 기록 조회 실패"
fi
echo ""

# ! --- 7. 비교용 SNAPSHOT ---
# @ compare.py가 지난 점검과 비교하는 값. 한 줄에 "키 값" 형식
# @ 키: disk port user sudo boot sshfail hwerr(점검 기간 커널 하드웨어 오류) reboot nicerr autorun audit acctchg cfgchg
echo "### SNAPSHOT ###"
df -P -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | awk 'NR > 1 { sub("%", "", $5); print "disk", $6, $5 }' || { query_failed '디스크 스냅샷 조회 실패'; echo 'SNAPSHOT_FIELD_FAILED disk'; }
ss -Htuln 2>/dev/null | awk '{ print "port", $1, $5 }' | sort -u || { query_failed '포트 스냅샷 조회 실패'; echo 'SNAPSHOT_FIELD_FAILED port'; }
awk -F: '$3 >= 1000 && $3 < 65534 { print "user", $1 }' /etc/passwd || { query_failed '계정 스냅샷 조회 실패'; echo 'SNAPSHOT_FIELD_FAILED user'; }
# 점(.)·백업 접미사 파일은 sudo의 includedir 규칙에 맞춰 제외한다.
sudo_files=(/etc/sudoers)
if [[ -d /etc/sudoers.d ]]; then
    while IFS= read -r -d '' entry; do sudo_files+=("$entry"); done < <(find /etc/sudoers.d -maxdepth 1 -type f ! -name '*.*' ! -name '*~' -print0)
fi
if ! awk '!/^[[:space:]]*(#|$)/ {print "sudo", $0}' "${sudo_files[@]}" | sort -u; then
    query_failed 'sudoers 스냅샷 조회 실패'
    echo 'SNAPSHOT_FIELD_FAILED sudo'
fi
if boot_time=$(uptime -s); then echo "boot $boot_time"; else
    query_failed '부팅 시각 조회 실패'; echo 'SNAPSHOT_FIELD_FAILED boot'
fi
if (( ssh_rc == 0 )); then echo "sshfail $ssh_fail"; else echo 'SNAPSHOT_FIELD_FAILED sshfail'; fi
if [[ -n $hw_err_count ]]; then echo "hwerr $hw_err_count"; else echo 'SNAPSHOT_FIELD_FAILED hwerr'; fi
if [[ -n $reboot_req ]]; then echo "reboot $reboot_req"; else echo 'SNAPSHOT_FIELD_FAILED reboot'; fi
echo "nicerr $nic_err"
printf '%s\n' "${autorun_snap[@]}" "${audit_snap[@]}" | sort -u
if [[ -n $acct_chg ]]; then echo "acctchg $acct_chg"; else echo 'SNAPSHOT_FIELD_FAILED acctchg'; fi
if [[ -n $cfg_chg ]]; then echo "cfgchg $cfg_chg"; else echo 'SNAPSHOT_FIELD_FAILED cfgchg'; fi
echo "### END SNAPSHOT ###"
echo ""

# ! --- 8. SSH 접속 성공 원본 ---
# @ compare.py 가 Ansible 서버 접속을 Ansible 실행 시각·키와 대조하는 데 쓴다. 분석(AI) 입력에서는 빠진다.
# @ 한 줄: 시각 계정 접속지 인증방식 키지문(없으면 -). 그 밖의 접속지는 "count 접속지 건수"
echo "### SSH_ACCEPTED ###"
journalctl --since "$SINCE" --no-pager -o short-iso _COMM=sshd _COMM=sshd-session 2>/dev/null | awk -v aip="$ANSIBLE_IP" -v akeys=" $ANSIBLE_KEYS " '{
    for (i = 4; i <= NF; i++) if ($i == "Accepted") {
        if (aip == "" || $(i + 5) == aip || ($NF ~ /^SHA256:/ && index(akeys, " " $NF " "))) print $1, $(i + 3), $(i + 5), $(i + 1), ($NF ~ /^SHA256:/ ? $NF : "-"); else n[$(i + 5)]++
        break } }
    END { for (k in n) print "count", k, n[k] }' | tail -n 3000
echo "### END SSH_ACCEPTED ###"
echo ""

echo "================================================="
echo "보고서 생성이 완료되었습니다."
echo "================================================="

# 수집 완전성은 표식과 종료 코드로 함께 전달한다.
echo "### COLLECTION_ERRORS ${CHECK_ERRORS} ###"
(( CHECK_ERRORS == 0 ))
