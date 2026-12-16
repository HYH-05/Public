#!/usr/bin/env python3
# ! 이번 점검 원본과 지난 점검 원본(baseline)을 비교해 변화와 지난 데이터를 마크다운으로 출력한다.
# @ 사용법: compare.py <이번 원본: reports/<시각>/raw/<호스트>.txt> <지난 원본: baseline/<호스트>.txt>
# * 지난 회차는 원본 데이터만 쓴다. 지난 AI 분석 결과는 읽지 않는다.
# * 경과 일수는 두 파일의 수정 시각으로 계산한다. (run.sh가 baseline을 cp -p로 저장)
import os
import re
import sys
from datetime import datetime, timedelta
from pathlib import Path

LOG_SHOW = 10  # @ 오류 로그 유형 변화를 항목별로 최대 몇 개까지 보여줄지


def read(path):
    try:
        return path.read_text(errors="replace")
    except OSError:
        return None


def snapshot(text):
    """SNAPSHOT 블록을 {키: {값,...}} 으로 읽는다. 없으면 None."""
    if not text or "### SNAPSHOT ###" not in text or "### END SNAPSHOT ###" not in text:
        return None
    block = text.split("### SNAPSHOT ###", 1)[1].split("### END SNAPSHOT ###", 1)[0]
    snap = {}
    for line in block.splitlines():
        key, _, val = line.strip().partition(" ")
        if key:
            snap.setdefault(key, set()).add(val.strip())
    return snap


def section(text, marker):
    """marker가 들어간 줄 다음부터 빈 줄 전까지를 돌려준다."""
    out, on = [], False
    for line in text.splitlines():
        if on:
            if not line.strip():
                break
            out.append(line.rstrip())
        elif marker in line:
            on = True
    return out


def log_kinds(text):
    """시스템 오류 로그 요약(uniq -c 결과)을 {유형: 건수} 로 읽는다."""
    kinds = {}
    for line in section(text, "시스템 오류 이상 로그 요약"):
        m = re.match(r"\s*(\d+)\s+(.+)", line)
        if m:
            kinds[m.group(2).strip()] = int(m.group(1))
    return kinds


def disk(snap):
    """{"/mount 71"} → {"/mount": 71}"""
    out = {}
    for v in snap.get("disk", ()):
        mount, _, pct = v.rpartition(" ")
        if pct.isdigit():
            out[mount] = int(pct)
    return out


def one(snap, key):
    vals = snap.get(key)
    return min(vals) if vals else None


# ! --- Ansible 서버 접속 대조 ---
# @ 원본의 SSH_ACCEPTED 블록에서 Ansible 서버 IP로 들어온 접속을 골라, Ansible 실행 시간대·키와 맞는지 나눈다.
# @ run.sh 가 환경변수로 넘긴다: ANSIBLE_SERVER_IP, ANSIBLE_KEY_FP(공백 구분), ANSIBLE_RUNS(실행 기록), REPORTS_DIR
RUN_BEFORE, RUN_AFTER = timedelta(minutes=1), timedelta(minutes=2)  # @ 실행 구간 앞뒤 여유
RUN_GAP = timedelta(minutes=30)  # @ 끝 기록 없이 끊긴 실행은 시작부터 이만큼을 실행 구간으로 본다


def ansible_runs():
    """Ansible 실행 구간 [(시작, 끝)]. 실행 기록(run_log 콜백) + 정기 점검 기록(reports/<시각>)."""
    runs = []
    log = os.environ.get("ANSIBLE_RUNS")
    if log:
        open_runs = {}
        for path in (Path(log + ".1"), Path(log)):
            for line in (read(path) or "").splitlines():
                f = line.split()
                if len(f) != 3:
                    continue
                try:
                    t = datetime.strptime(f[0], "%Y-%m-%dT%H:%M:%S%z")
                except ValueError:
                    continue
                if f[2] == "start":
                    if f[1] in open_runs:  # @ 끝 기록 없이 끊긴 실행
                        runs.append((open_runs[f[1]], open_runs[f[1]] + RUN_GAP))
                    open_runs[f[1]] = t
                elif f[2] == "end" and f[1] in open_runs:
                    runs.append((open_runs.pop(f[1]), t))
        runs += [(s, s + RUN_GAP) for s in open_runs.values()]
    reports = os.environ.get("REPORTS_DIR")
    if reports and Path(reports).is_dir():
        for d in Path(reports).glob("20*"):
            try:
                start = datetime.strptime(d.name, "%Y%m%d_%H%M%S").astimezone()
            except ValueError:
                continue
            end_file = d / "ansible.log"
            end = datetime.fromtimestamp(end_file.stat().st_mtime).astimezone() if end_file.exists() else start
            runs.append((start, end))
    return [(s - RUN_BEFORE, e + RUN_AFTER) for s, e in runs]


def ansible_section(text):
    ip = os.environ.get("ANSIBLE_SERVER_IP", "")
    keys = set(os.environ.get("ANSIBLE_KEY_FP", "").split())
    print("## Ansible 서버 접속 대조 (스크립트 계산)")
    if not ip:
        print("- Ansible 서버 IP 미설정: 대조 안 함")
        return
    if not text or "### SSH_ACCEPTED ###" not in text:
        print("- SSH 접속 원본 없음: 대조 불가")
        return
    block = text.split("### SSH_ACCEPTED ###", 1)[1].split("### END SSH_ACCEPTED ###", 1)[0]
    runs = ansible_runs()
    ok, bad, others, key_src = 0, [], {}, {}
    for line in block.splitlines():
        f = line.split()
        if len(f) == 3 and f[0] == "count":  # @ 점검 스크립트가 줄여 보낸 그 밖의 접속지
            others[f[1]] = others.get(f[1], 0) + int(f[2])
            continue
        if len(f) < 5:
            continue
        try:
            t = datetime.strptime(f[0], "%Y-%m-%dT%H:%M:%S%z")
        except ValueError:
            continue
        user, src, method, fp = f[1], f[2], f[3], f[4]
        # @ Ansible 서버 IP 이거나 Ansible 키면 대조 대상이다. (NAT 너머 서버는 Ansible 접속 IP가 다르게 보인다)
        if src != ip and fp not in keys:
            others[src] = others.get(src, 0) + 1
            continue
        if fp in keys:
            key_src[src] = key_src.get(src, 0) + 1
        in_run = any(s <= t <= e for s, e in runs)
        if fp in keys and in_run:
            ok += 1
        else:
            why = "Ansible 키 아님" if fp not in keys else "Ansible 실행 기록 밖"
            bad.append(f"{t:%Y-%m-%d %H:%M:%S} {user} {src} {method} {fp} ({why})")
    print(f"- 기준: Ansible 서버 {ip}, 키 {len(keys)}개, 실행 기록 {len(runs)}건 (Ansible 실행 기록 + 정기 점검 기록)")
    print(f"- Ansible 서버 IP·키 접속 {ok + len(bad)}건: 실행 시간대·키 일치 {ok}건 / 불일치 {len(bad)}건")
    if key_src:
        print("- Ansible 키 접속지: " + ", ".join(f"{k} {v}건" for k, v in sorted(key_src.items(), key=lambda x: -x[1])))
    for b in bad[-20:]:
        print(f"  - {b}")
    if len(bad) > 20:
        print(f"  - 그 외 {len(bad) - 20}건")
    if others:
        print("- 그 밖의 접속지별 성공 건수: " + ", ".join(f"{k} {v}건" for k, v in sorted(others.items(), key=lambda x: -x[1])[:10]))
    print()


cur_path, base_path = Path(sys.argv[1]), Path(sys.argv[2])
cur_text, base_text = read(cur_path), read(base_path)
cur, base = snapshot(cur_text), snapshot(base_text)
ansible_section(cur_text)

print("## 지난 점검 대비 변화 (스크립트 계산)")
if cur is None:
    print("- 이번 점검에 비교용 데이터 없음 (수집 실패)")
    sys.exit(0)
if base is None:
    print("- 비교할 지난 기록 없음 (이번 점검이 기준선)")
    sys.exit(0)

base_time = datetime.fromtimestamp(base_path.stat().st_mtime)
days = (cur_path.stat().st_mtime - base_path.stat().st_mtime) / 86400
print(f"- 비교 기준: {base_time:%Y-%m-%d %H:%M} 점검 ({days:.0f}일 전)")

changes = []
invalid = cur.get("SNAPSHOT_FIELD_FAILED", set()) | base.get("SNAPSHOT_FIELD_FAILED", set())
for key in invalid:
    cur.pop(key, None)
    base.pop(key, None)
    changes.append(f"- {key}: 이번 또는 지난 수집 실패로 비교 불가")

cd, bd = disk(cur), disk(base)
for m in sorted(cd.keys() | bd.keys()):
    if m in cd and m in bd:
        if cd[m] != bd[m]:
            changes.append(f"- 디스크 {m}: {bd[m]}% → {cd[m]}% ({cd[m] - bd[m]:+d}%p)")
    elif m in cd:
        changes.append(f"- 디스크 {m}: 새로 보임 ({cd[m]}%)")
    else:
        changes.append(f"- 디스크 {m}: 이번에 안 보임 (지난번 {bd[m]}%)")

# @ 지난 기준선에 키 자체가 없으면(수집 항목 추가 직후) 전부 '추가'로 나오지 않게 비교를 건너뛴다.
first_run = set()
for key in ("reboot", "nicerr", "autorun", "audit", "acctchg", "cfgchg"):
    if key in cur and key not in base:
        changes.append(f"- {key}: 이번 점검부터 수집 (비교 기준 없음)")
        cur.pop(key)
        first_run.add(key)

for key, label in (("port", "리스닝 포트"), ("user", "계정"), ("sudo", "관리자 권한 항목(sudoers/Administrators)"),
                   ("autorun", "자동 실행 항목"), ("audit", "감사 정책 설정")):
    if key in first_run:
        continue
    c, b = cur.get(key, set()), base.get(key, set())
    changes += [f"- {label} 추가: `{x}`" for x in sorted(c - b)]
    changes += [f"- {label} 제거: `{x}`" for x in sorted(b - c)]

cb, bb = one(cur, "boot"), one(base, "boot")
if cb and bb and cb != bb:
    changes.append(f"- 재부팅 발생: 부팅 시각 {bb} → {cb}")

cs, bs = one(cur, "sshfail"), one(base, "sshfail")
if cs is not None and bs is not None and cs != bs:
    changes.append(f"- 로그인 실패 건수(Linux SSH / Windows 4625, 각 점검 기간 기준): {bs} → {cs}")

ch, bh = one(cur, "hwerr"), one(base, "hwerr")
if ch is not None and bh is not None and ch != bh:
    changes.append(f"- 하드웨어 오류 건수(Linux 커널 / Windows WHEA·RAID, 각 점검 기간 기준): {bh} → {ch}")

for key, label in (("reboot", "재부팅 필요"), ("nicerr", "NIC 송수신 오류 누적(부팅·어댑터 시작 이후)"),
                   ("acctchg", "계정·그룹 변경 기록 건수(각 점검 기간 기준)"),
                   ("cfgchg", "설정 변경 감사 기록 건수(각 점검 기간 기준)")):
    c, b = one(cur, key), one(base, key)
    if c is not None and b is not None and c != b:
        changes.append(f"- {label}: {b} → {c}")

# @ 오류 로그 유형: 이번에 처음 나온 것 / 사라진 것 / 두 번 다 있는데 건수가 바뀐 것
ck, bk = log_kinds(cur_text), log_kinds(base_text)
new = sorted(ck.keys() - bk.keys(), key=lambda k: -ck[k])
gone = sorted(bk.keys() - ck.keys(), key=lambda k: -bk[k])
moved = sorted((k for k in ck.keys() & bk.keys() if ck[k] != bk[k]), key=lambda k: -abs(ck[k] - bk[k]))
for label, keys, fmt in (
    ("새 오류 로그 유형", new, lambda k: f"({ck[k]}건) `{k}`"),
    ("이번 상위 로그에서 미관측 (해소 여부 미확인)", gone, lambda k: f"(지난번 {bk[k]}건) `{k}`"),
    ("오류 로그 건수 변화", moved, lambda k: f"{bk[k]} → {ck[k]}건 `{k}`"),
):
    changes += [f"- {label}: {fmt(k)}" for k in keys[:LOG_SHOW]]
    if len(keys) > LOG_SHOW:
        changes.append(f"- {label}: 그 외 {len(keys) - LOG_SHOW}종")

print("\n".join(changes) if changes else "- 변화 없음")

# ! --- 지난 점검 원본 데이터 (판단 근거가 아닌 비교 참고용) ---
print()
print(f"## 지난 점검 데이터 (참고용, {base_time:%Y-%m-%d %H:%M} 점검 원본)")
for title, marker in (
    ("일별 1분 부하", "일별 1분 부하"),
    ("일별 CPU 사용률", "일별 CPU 사용률"),
    ("일별 메모리 사용률", "일별 메모리 사용률"),
    ("일별 스왑 사용률", "일별 스왑 사용률"),
    ("시스템 오류 로그 요약", "시스템 오류 이상 로그 요약"),
):
    if marker not in base_text:  # @ OS 에 없는 항목(리눅스의 CPU 사용률, Windows 의 1분 부하)은 건너뛴다
        continue
    print(f"[{title}]")
    print("\n".join(section(base_text, marker)) or "(기록 없음)")
print("[SNAPSHOT]")
print(base_text.split("### SNAPSHOT ###", 1)[1].split("### END SNAPSHOT ###", 1)[0].strip())
