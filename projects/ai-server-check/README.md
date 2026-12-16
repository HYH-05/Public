# ai-server-check

Ansible로 Linux·Windows 서버 점검 데이터를 수집하고, 지난 점검 원본과 기계적으로 비교한 뒤 Claude(`claude -p`)가 서버별 분석·종합 보고서를 만들어 Slack으로 보낸다.

## 흐름

```
run.sh
 ├─ collect.yml          대상 서버에서 점검 스크립트 실행 → reports/<시각>/raw/<호스트>.txt
 │                         Linux: files/health_check.sh  /  Windows: files/health_check.ps1
 ├─ report_status.py     수집 상태 판정 (ok / partial / failed)
 ├─ compare.py           baseline/<호스트>.txt 와 비교 (디스크·포트·계정·관리자 권한·재부팅·로그인 실패·하드웨어 오류·오류 로그 유형·
 │                         재부팅 필요·NIC 오류·자동 실행·감사 정책·계정 변경·설정 변경) + Ansible 서버 접속 대조
 ├─ claude -p            서버별 분석 (도구 비활성화)
 │                         Linux: prompts/server.md  /  Windows: prompts/server_windows.md
 ├─ claude -p            prompts/summary.md 로 종합
 ├─ report_status.py     분석 검증·등급 집계, baseline 갱신
 └─ notify_slack.py      Slack 전송 (종합 보고 + 서버별 분석 zip, 원본 제외)
```

* 지난 AI 분석 결과는 다음 분석에 넣지 않는다. 비교는 수집 데이터끼리만 한다.
* `/etc/shadow` 해시는 수집 단계에서 알고리즘 ID만 남기고 마스킹한다.
* 두 스크립트의 출력 구조(섹션, `### SNAPSHOT ###` 블록, `### COLLECTION_ERRORS N ###` 표식)는 같다. 그래서 비교·집계·알림 단계는 OS 구분 없이 공통으로 쓴다.
* 서버별 분석 프롬프트는 원본의 `점검 대상 OS: Windows` 줄로 고른다.

## 구성 파일

| 파일 | 설명 |
|---|---|
| `run.sh` | 전체 실행 (flock 중복 방지, 단계별 실패 기록) |
| `collect.yml` | 점검 스크립트 배포·실행·결과 회수. `windows` 그룹 여부로 Linux/Windows 블록을 나눈다 |
| `files/health_check.sh` | Linux 점검 스크립트 |
| `files/health_check.ps1` | Windows 점검 스크립트 (**UTF-8 BOM 으로 저장**, 없으면 PowerShell 5.1 에서 한글 파싱 실패) |
| `files/ai_perflog_start.ps1` | Windows 성능 이력 수집기 정리·시작 (예약 작업이 실행, UTF-8 BOM) |
| `setup_tools.yml` | 점검 보조 도구·감사 설정 (처음 한 번, 서버 추가 시). `run.sh` 는 실행하지 않는다 |
| `callback_plugins/run_log.py` | Ansible 실행 시작·끝을 `logs/ansible_runs.log` 에 기록 (플레이북·ad-hoc 공통) |
| `compare.py` | 지난 점검 대비 변화 계산 |
| `report_status.py` | 수집/분석 상태 판정, 등급 집계 |
| `notify_slack.py` | Slack 메시지·보고서 업로드 |
| `prompts/` | Linux·Windows 서버별 분석, 종합 분석 프롬프트 |
| `tests/check_pipeline.py` | 파이프라인 검증 |
| `docs/windows-openssh-setup.md` | Windows 대상 OpenSSH Server 구성 절차 |

## Linux / Windows 점검 항목 비교

| 항목 | Linux | Windows | 차이 |
|---|---|---|---|
| 재부팅/가동시간 | `uptime -s` | `LastBootUpTime` + 재부팅/종료 이벤트(41, 1074, 6005, 6006, 6008) | Windows는 종료 요청자(1074)와 비정상 종료(41/6008)까지 본다 |
| 시간 동기화 | `timedatectl` 동기화 여부 + 시간 오차(`chronyc tracking`, 없으면 `timedatectl timesync-status`) | W32Time 서비스 상태 + `w32tm /query /status` + 시간 오차(`w32tm /stripchart`) | 같은 목적 |
| CPU 부하 | 현재 부하 + sar **일별 1분 부하 평균/최대** | 현재값(1초 간격 5회) + PerfMon **일별 CPU 사용률·프로세서 대기열 평균/최대** | Linux는 부하(load), Windows는 사용률(%)과 대기열 |
| 메모리 | 현재값 + sar **일별 사용률 평균/최대** | 현재값·커밋·페이지 파일 + PerfMon **일별 메모리·커밋 사용률 평균/최대** | 둘 다 5~10분 간격 기록 기준 |
| 스왑 | 현재 사용률 + sar **일별 %swpused 평균/최대** | 커밋 사용률·페이지 파일 (위 메모리 행) | Windows는 커밋 사용률이 같은 역할 |
| 디스크 | `df` (마운트별) | 드라이브별 사용률 | 같은 목적 |
| inode | `df -i` | 없음 | NTFS에는 해당 개념이 없다 |
| 프로세스 | 개수 + 전체 프로세스 트리 | 개수 + 메모리 상위 15개 | Windows는 부모-자식 관계를 보지 않는다 |
| 포트 | `ss -tulnp` | TCP Listen + UDP (49152 이상 동적 포트 제외) | 같은 목적 |
| 서비스 | `systemctl --failed` | 자동 시작인데 멈춘 서비스 + 종료 코드 | Windows는 정상 중지(트리거 시작 등)가 섞여 종료 코드로 구분한다 |
| 임시 디렉토리 | /tmp, /var/tmp, /dev/shm 파일 목록 300건 + lsof | 폴더별 파일 수·크기 + 기간 내 실행형 파일 | Windows는 범위를 좁혔고 사용 중인 파일은 보지 않는다 |
| 계정 | 셸을 가진 시스템 계정, UID 1000 이상, shadow(해시 마스킹) | 로컬 계정 (활성 여부, 마지막 로그온, 비밀번호 변경일) | Windows는 비밀번호 해시를 다루지 않는다 |
| 관리자 권한 | sudoers | Administrators, Remote Desktop Users 구성원 | 같은 목적 |
| 커널 로그 | 커널 warning 이상 | System 로그 경고 요약 | 대응 항목 |
| 시스템 오류 로그 | journal err 이상 요약 + 원문 | System·Application 치명/오류 요약 + 원문 | Windows는 앱 오류 수준이 이벤트 로그에 남아 앱 오류도 잡힌다 |
| 로그인 성공 | `last` 전체 | 4624 중 대화형·네트워크·잠금해제·RDP·캐시 | 서비스/시스템 로그온 제외 |
| 로그인 실패 | SSH 실패 | 4625 전체 (SSH, RDP, 네트워크) | Windows가 범위가 더 넓다 |
| 업데이트·백신 | 마지막 패키지 갱신일·최근 갱신 목록 (Debian 계열 dpkg 로그, RHEL 계열 rpm 설치 시각) + 설치된 최신 커널·실행 중 커널 | 마지막 업데이트 설치일, Defender 상태 | RHEL 계열 rpm 기록은 설치·갱신을 구분하지 않는다. 백신은 Windows에만 있다 |
| 장비 정보 | DMI 제조사·모델·BIOS, `systemd-detect-virt` | `Win32_ComputerSystem`·`Win32_BIOS` | 가상 머신이면 아래 하드웨어 항목은 건너뛴다 |
| 메모리 ECC | EDAC 컨트롤러·DIMM별 수정/수정 불가 건수 (부팅 이후 누적) | WHEA 90일: 구성 요소·오류 유형별 건수, 월별 추세, 위치값(Node/Card/Module) + 메모리 모듈 목록 | Windows는 기간 추세, Linux는 부팅 이후 누적. EDAC 미로드 장비는 확인 불가 |
| 하드웨어 오류 로그 | 커널 로그 90일 (EDAC, MCE, I/O error, ATA/NVMe 오류, md 이상) 유형별·월별 | WHEA (위와 같음) | |
| RAID | `/proc/mdstat` + `lspci -k` 컨트롤러·드라이버 + 드라이버 오류 로그 + 관리 도구(storcli/perccli/arcconf/ssacli, PATH) 상태 | 컨트롤러 드라이버 System 로그 + 관리 프로그램 Application 로그(90일 경고 이상) + 관리 도구(PATH 또는 Program Files) 상태 | 제조사 무관. 관리 도구가 없으면 어레이·배터리는 확인 불가로 표시 |
| 디스크 상태 | `smartctl` 판정 + 재할당·대기·수정불가 섹터, NVMe 경고·마모 (Adaptec 뒤 실제 디스크는 `-d aacraid`) | `Get-PhysicalDisk` 상태 + `smartctl` (같은 값) | Windows에서 RAID 컨트롤러 뒤 디스크는 가상 디스크로만 보인다 |
| 재부팅 필요 | `/var/run/reboot-required`(Debian 계열), `needs-restarting -r`(RHEL 계열) | RebootRequired·RebootPending 레지스트리 키 | 같은 목적 |
| NIC 오류 | sysfs 통계 (수신·송신 오류, CRC, 버림) | `Get-NetAdapterStatistics` | Linux는 부팅 이후, Windows는 어댑터 시작 이후 누적 |
| 자동 실행 | systemd 활성 서비스·타이머, cron 파일(해시·실행 경로), cron 주기 스크립트 | `autorunsc` (Microsoft 서명 항목 제외, 서명·실행 경로) | cron 명령 인자·Launch String은 비밀값 우려로 수집하지 않는다 |
| 감사 정책 | auditd 상태, `auditctl -s`·규칙 수 | `auditpol` 로그온·사용자 계정 관리·보안 그룹 관리 (GUID로 조회) | 로그인·계정 변경 기록이 남는 전제 확인 |
| 설정 변경 | auditd 규칙 `ai_*`(계정 파일, sudoers, sshd_config, cron, systemd 유닛) 변경 기록: 시각·파일·exe·auid | 4697·7045 서비스 설치, 4698·4699·4702 예약 작업, 4663 sshd_config 쓰기 | `setup_tools.yml` 이 규칙·감사 정책을 배포한다 |
| 계정·그룹 변경 | journal의 useradd·usermod·userdel·groupadd·groupmod·groupdel·gpasswd·passwd·chpasswd·chage | Security 4720·4722~4726·4732·4733·4738 | 기존 로그만 읽는다 |
| SSH 접속 원본 | journal sshd `Accepted` (시각·계정·접속지·키 지문) | `OpenSSH/Operational` `Accepted` | Ansible 서버 IP·키 접속만 원본, 나머지는 접속지별 건수. AI 입력에서는 빠진다 |

### SNAPSHOT 키 (compare.py 비교 대상)

| 키 | Linux | Windows |
|---|---|---|
| `disk` | 마운트 경로 사용률 | 드라이브 문자 사용률 |
| `port` | `tcp/udp 주소:포트` | 같은 형식 |
| `user` | UID 1000 이상 계정 | 로컬 계정 (비활성 표시) |
| `sudo` | sudoers 유효 줄 | Administrators 구성원 |
| `boot` | 부팅 시각 | 부팅 시각 |
| `sshfail` | SSH 로그인 실패 건수 | 4625 로그인 실패 건수 |
| `hwerr` | 점검 기간 커널 하드웨어 오류 건수 | 점검 기간 WHEA + RAID 경고 건수 |
| `reboot` | 재부팅 필요 (yes/no) | 같음 |
| `nicerr` | NIC 수신·송신 오류 합계 | 같음 |
| `autorun` | systemd 유닛, cron 파일 해시, cron 주기 스크립트 | autorunsc 항목 (분류, 이름) |
| `audit` | auditd 상태, 커널 감사 활성, 규칙 수 | 하위 범주별 감사 설정 |
| `acctchg` | 점검 기간 계정·그룹 변경 기록 건수 | 같음 |
| `cfgchg` | 점검 기간 설정 변경 감사 기록 건수 | 같음 |

* 기준선에 없던 키는 첫 회차에 비교하지 않고 "이번 점검부터 수집"으로만 표시한다.

### 하드웨어 점검 범위

* 수정 가능한 오류는 추세가 중요해 점검 기간(기본 7일)과 별도로 **90일**을 본다.
* BMC(IPMI SEL)는 수집하지 않는다. 팬·전원·온도·섀시 경고 같은 BMC 전용 이벤트는 각 장비의 BMC 웹 콘솔에서 확인한다.
* 분석 프롬프트의 판단 기준
    * 수정된 메모리 오류 반복 → 주의, 증가 추세나 같은 위치 집중 → 위험, 수정 불가 오류 → 위험
    * RAID 어레이 이상, SMART 실패, 재할당·대기·수정불가 섹터 → 위험 / RAID 배터리 없음·Write-Through → 주의
    * 도구·드라이버가 없어 못 본 항목은 정상이 아니라 확인 불가

### 운영 상태 추가 점검의 판단 기준

| 항목 | 판단 |
|---|---|
| 재부팅 필요·가동 기간 | **참고 정보.** 원인(패키지, Windows Update)만 적고 등급·이상 징후·조치 권고에 반영하지 않는다. 예정에 없던 재부팅(부팅 시각 변화)은 별개로 확인 필요 |
| NIC 오류 | 수신·송신 오류나 CRC가 0이 아니면 주의, 지난 점검보다 늘면 확인 필요. 버림(dropped)만 있으면 참고 |
| 자동 실행 | 지난 점검 대비 새 항목은 확인 필요. 그중 서명 없음·미확인, 임시·사용자 폴더 경로는 주의. 기존 항목은 서명 미확인만으로 등급을 올리지 않는다 |
| 감사 정책 | 꺼져 있거나 auditd 미설치는 근거 없음으로 적고 등급 미반영. 지난 점검보다 약해지면 위험 |
| 설정 변경 기록 | 패키지 관리자나 Ansible 실행 시간대의 변경은 운영 변경, 그 밖은 확인 필요 |
| 계정·그룹 변경 | 지난 점검 대비 계정·권한 변화와 대조. 기록으로 설명되지 않는 변화는 위험 |
| 시간 오차 | 1초 이상이면 주의 |
| Ansible 서버 접속 | 대조 결과 일치는 정상 자동화 접속, 불일치는 확인 필요(주의) |

### Windows 점검의 한계

* 부하·메모리 이력은 `setup_tools.yml` 이 만든 PerfMon 수집기(`AI_Check`, 5분 간격)로 본다. 수집기를 만들기 전 기간은 이력이 없다.
    * 수집 카운터: `\Processor(_Total)\% Processor Time`, `\System\Processor Queue Length`, `\Memory\Available MBytes`, `\Memory\% Committed Bytes In Use` (영어 이름 그대로 한국어 OS 에서 동작 확인)
    * 순환 형식(`bincirc`)은 이어쓰기(`-a`)가 되지 않아 수집기를 시작할 때마다 번호 붙은 새 파일이 생긴다. 이전 기록은 이전 파일에 남는다.
    * 용량: 파일마다 100MB 순환, 지금 파일을 뺀 이전 파일은 **최대 15개, 합계 100MB 이하**로 정리 → 전체 최대 200MB
    * 점검·재부팅·수동 재시작마다 파일이 하나씩 생긴다(점검 주기 기준 주 1개). 이전 파일이 15개를 넘거나 합계가 100MB 를 넘으면 오래된 것부터 지운다. 주 1회 점검이면 약 15주치가 남는다.
    * 예약 작업 `AI_Check PerfLog`: 부팅 시(1분 지연) + 매일 03:00, 정리 후 수집기가 멈춰 있으면 시작. 수동 재시작으로 생긴 파일도 다음 실행 때 정리된다.
    * 기록 중인 파일은 수집기가 닫기 전에는 읽을 수 없다. 그래서 점검 스크립트가 수집기를 잠깐 멈춰 읽고 정리·시작 스크립트로 바로 다시 켠다. 점검마다 새 파일이 하나 생기고, 기록 공백은 몇 초다. 점검 시점에 이미 멈춰 있던 수집기는 켜지 않고 "수집 중지"로 보고한다.
* SSH 로그온은 4624에 접속지 IP가 `-`로 남는다. 그래서 Ansible 서버 접속 대조에는 `OpenSSH/Operational` 로그를 쓴다.

## Ansible 서버 접속 대조

Ansible 서버의 접속을 IP만으로 예외 처리하지 않고 실행 기록과 대조한다. Ansible 서버가 탈취된 경우의 접속까지 정상으로 보이지 않게 하기 위해서다.

* 대조 대상: Ansible 서버 IP 이거나 Ansible 키 지문인 SSH 접속 (NAT 너머 서버는 접속 IP가 다르게 보여 키로도 고른다)
* 일치 조건: Ansible 키 + 실행 구간(시작 1분 전 ~ 끝 2분 후) 안
* 실행 구간 출처: `logs/ansible_runs.log`(이 프로젝트 폴더에서 실행한 플레이북·ad-hoc) + `reports/<시각>/`(정기 점검)
* 불일치(`Ansible 키 아님`, `Ansible 실행 기록 밖`)는 분석에서 확인 필요로 다룬다
* 다른 폴더(다른 `ansible.cfg`)에서 실행한 Ansible 은 실행 기록이 남지 않아 불일치로 나온다
* 설정값(`run.sh` 환경변수): `ANSIBLE_SERVER_IP`(기본 `hostname -I` 첫 주소), `ANSIBLE_KEY_FP`(기본 `~/.ssh/id_*.pub` 지문)

## 점검 보조 도구 설치 (`setup_tools.yml`)

| 대상 | 설치 | 비고 |
|---|---|---|
| Linux 물리 장비 | `smartmontools` | 가상 머신은 건너뛴다 |
| RHEL 계열 | `yum-utils` (`needs-restarting`) | 명령이 없을 때만 설치한다 |
| Windows | smartmontools 7.5 (`/SO x64,smartctl,drivedb,uninst`) | smartd 서비스는 등록하지 않는다. 설치 파일은 SHA-256으로 검증한다 |
| Windows | `C:\Tools\autorunsc64.exe` | 배포 후 Microsoft 서명을 확인한다 |
| Linux | auditd (없을 때만, RHEL 10 계열은 `audit-rules` 포함) + `/etc/audit/rules.d/ai-check.rules` | 쓰기·속성 변경 감시만. 있는 경로만 규칙에 넣고 `augenrules --load` 로 반영 |
| Windows | 감사 정책 보안 시스템 확장·기타 개체 액세스·파일 시스템(성공), `sshd_config` SACL, OpenSSH 이벤트 로그 20MB | 하위 범주는 GUID 로 설정 (OS 언어 무관) |
| Windows | PerfMon 수집기 `AI_Check` + 정리·시작 스크립트 `C:\Tools\ai_perflog_start.ps1` + 예약 작업 `AI_Check PerfLog` | 5분 간격, 이전 파일 최대 15개·전체 최대 200MB. "Windows 점검의 한계" 참고 |

* 점검 도구는 상시 실행되는 서비스나 새 로그를 만들지 않는다. 예외는 Windows 성능 이력(최대 200MB, Linux sar 에 대응)이다.
* 감사 설정은 감시 대상이 바뀔 때만 기록한다. 평소 로그 증가는 거의 없다.
* 저장소가 응답하지 않는 서버는 패키지 설치를 5분 뒤 건너뛰고 나머지 설정을 계속한다.
* 설치 방식은 OS 마다 다르다.

| 대상 | 방식 | 이유 |
|---|---|---|
| Linux 패키지 | 각 서버가 자기 OS 저장소(apt, dnf, yum)에서 설치 | 배포판·버전별 패키지와 의존성(이미 깔린 라이브러리 버전)을 저장소가 맞춰 주고, 늘 최신 보안 패치판이 들어간다 |
| Windows 도구 | Ansible 서버가 내려받아 검증한 뒤 각 서버로 복사해 설치 | 이 도구들을 받아 올 기본 저장소가 없고(winget 은 Windows Server 기본 미포함), 서버마다 인터넷이 된다는 보장이 없다. 파일 하나로 끝나 의존성 문제도 없다 |
| 설정 파일(감사 규칙, 정리 스크립트) | Ansible 서버에서 배포 | |

* 설치 파일은 Ansible 서버의 `files/setup/` 에 내려받는다. 저장소에는 올리지 않는다.
* 인터넷이 안 되는 Linux 서버가 늘어나면 패키지를 하나씩 준비하기보다 Ansible 서버를 저장소 캐시 프록시(apt-cacher-ng 등)로 두는 방식이 맞다. 의존성·버전은 각 OS 저장소 기준 그대로 유지된다.
* 도구가 없는 서버도 점검은 계속 돈다. 해당 항목만 확인 불가로 남는다.

```
ansible-playbook setup_tools.yml --check --diff   # 미리 보기
ansible-playbook setup_tools.yml [--limit <호스트>]
```

### 인터넷이 안 되는 RHEL 계열 서버

저장소에 접속할 수 없는 서버는 패키지 설치 단계가 5분 뒤 실패로 넘어간다. 나머지 설정(감사 규칙 등)은 그대로 적용된다. 필요한 패키지는 Ansible 서버에서 받아 넘겨 한 번만 수동으로 설치한다. 설치 후에는 플레이북이 명령이 있는 것을 보고 설치 단계를 건너뛴다.

1. Ansible 서버에서 해당 OS 버전 저장소(지원 종료 버전은 vault)의 RPM과 의존 패키지를 받는다.
    * 예: CentOS 7 `yum-utils` → `yum-utils`, `python-kitchen`, `python-chardet`, `libxml2-python`
    * `libxml2-python` 처럼 기존 라이브러리와 짝인 패키지는 서버에 설치된 버전(`rpm -q libxml2`)과 같은 버전을 받는다.
2. 대상 서버 `/tmp` 로 복사하고 서명을 확인한다: `rpm -K *.rpm` (모두 OK 가 아니면 중단)
3. 의존성을 확인한다: `rpm -qpR <패키지>.rpm`
4. 저장소 없이 받은 파일만 설치한다: `yum -y --disablerepo='*' localinstall <파일들>`
5. 동작을 확인하고(`needs-restarting -r`) 복사한 RPM 을 지운다.

* 저장소 설정(`/etc/yum.repos.d/`)은 바꾸지 않는다. 바꾸면 이후 `yum update` 가 밀린 업데이트를 한꺼번에 설치할 수 있다.

## 준비

1. `inventory.example.ini` 를 `inventory.ini` 로 복사하고 대상 호스트를 채운다.
2. Windows 대상은 `docs/windows-openssh-setup.md` 순서로 OpenSSH Server와 키를 구성한다.
    * SSH 기본 셸을 바꾸지 않았으면 인벤토리에 `ansible_shell_type=cmd`, PowerShell로 바꿨으면 `powershell` 을 지정한다.
    * 내장 Administrator 가 비활성화된 서버는 관리자 그룹의 다른 로컬 계정을 호스트별 `ansible_user` 로 지정한다.
3. `prompts/server.md`, `prompts/server_windows.md` 의 `<ADMIN_PC_IP>` 를 관리자 PC 주소로 바꾼다. 이 주소의 원격 접속(SSH 22, RDP 3389) 로그인 성공은 정상 접속으로 분류된다.
4. `ansible-playbook setup_tools.yml` 로 점검 보조 도구와 감사 설정을 배포한다. 서버를 추가할 때도 해당 서버에 실행한다.
5. Slack 설정 파일(기본 `/root/.config/ai_check/slack.env`)에 `SLACK_BOT_TOKEN`, `SLACK_CHANNEL` 을 둔다. 저장소에는 올리지 않는다.
6. `claude` CLI 로그인 후 `./run.sh` 로 실행한다. 일부만 점검할 때는 `./run.sh --limit windows` 처럼 대상을 제한한다.

`reports/`, `raw/`, `baseline/` 은 서버 점검 원본이 들어가므로 저장소에 올리지 않는다.
