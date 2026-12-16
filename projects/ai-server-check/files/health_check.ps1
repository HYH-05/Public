<#
# ! 중요 정보, 코드 요약 등
# @ 일반 정보(로직 설명)
# * 규칙, 정책 등

# ! .SYNOPSIS
# !     Windows 서버의 핵심 시스템 상태, 보안, 로그를 점검한다. health_check.sh 의 Windows 판이다.
# ! .NOTES
# !     - [중요] UTF-8 with BOM 으로 저장해야 Windows PowerShell 5.1 에서 한글이 깨지지 않는다.
# !     - 첫 번째 인자로 점검 기간(일)을 받는다. (기본 7)
# !     - 출력 구조는 리눅스판과 같다: 섹션 머리말, "시스템 오류 이상 로그 요약", SNAPSHOT 블록, COLLECTION_ERRORS 표식.
# !       compare.py / report_status.py 가 그대로 읽는다.
# !     - 카운터 이름은 OS 언어에 따라 바뀌므로 Get-Counter 대신 CIM 클래스를 쓴다.
#>
# @ 두 번째·세 번째 인자: Ansible 서버 IP, Ansible 키 지문(공백 구분) (run.sh 가 넘긴다).
# @ SSH 접속 원본에서 이 IP 또는 이 키의 접속만 그대로 남기고 나머지는 접속지별 건수로 줄인다. (NAT 너머 서버는 IP가 다르게 보인다)
param([int]$CheckDays = 7, [string]$AnsibleIp = '', [string]$AnsibleKeys = '')

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($CheckDays -lt 1) { $CheckDays = 7 }
$script:CheckErrors = 0
$Since = (Get-Date).AddDays(-$CheckDays)
$WarningThreshold = 80
$Fmt = 'yyyy-MM-dd HH:mm:ss'

# @ 항목별로 실패를 기록하고 마지막 종료 코드에 반영한다.
function Query-Failed([string]$msg) {
    $script:CheckErrors++
    "[조회 실패] $msg"
}

function Print-Header([string]$title) {
    ''
    ">> $title"
    '================================================='
}

function Separator { ''; '-------------------------------------------------'; '' }

# @ 결과가 없을 때 Get-WinEvent 가 내는 오류는 0건으로 본다.
function Get-Events([hashtable]$Filter, [int]$Max = 5000) {
    try { @(Get-WinEvent -FilterHashtable $Filter -MaxEvents $Max -ErrorAction Stop) }
    catch {
        if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') { @() } else { throw }
    }
}

# @ 외부 명령(w32tm 등)은 OEM 코드페이지로 출력하므로 그 인코딩으로 읽는다.
function Invoke-Native([scriptblock]$Block) {
    $saved = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
        & $Block 2>&1 | ForEach-Object { "$_" }
    } finally { [Console]::OutputEncoding = $saved }
}

# @ 같은 메시지를 묶기 위해 첫 줄만 쓰고 숫자는 # 으로 바꾼다.
function Event-Key($e) {
    $msg = if ($e.Message) { ($e.Message -split "`r?`n")[0] } else { '(메시지 없음)' }
    # * WHEA는 첫 줄이 모두 같아 구성 요소 줄을 붙인다.
    if ($e.ProviderName -eq 'Microsoft-Windows-WHEA-Logger' -and $e.Message) {
        $msg += ' ' + (($e.Message -split "`r?`n" | Where-Object { $_ -match '[:：]' } | ForEach-Object { $_.Trim() }) -join ', ')
    }
    "$($e.ProviderName) [$($e.Id)] " + ($msg -replace '\d+', '#')
}

function Event-Line($e) {
    $msg = if ($e.Message) { ($e.Message -split "`r?`n")[0] } else { '(메시지 없음)' }
    "$($e.TimeCreated.ToString($Fmt)) $($e.LevelDisplayName) $($e.ProviderName) [$($e.Id)] $msg"
}

function Group-Count($items, [int]$Top) {
    $items | Group-Object | Sort-Object Count -Descending | Select-Object -First $Top |
        ForEach-Object { '{0,7} {1}' -f $_.Count, $_.Name }
}

'================================================='
' 주간 시스템 상태 점검 보고서'
'================================================='
"점검 대상 OS: Windows"
"보고서 생성 시각: $((Get-Date).ToString($Fmt))"
"점검 기간: 최근 ${CheckDays}일 ($($Since.ToString($Fmt)) 부터)"

# ! --- 1. 시스템 기본 상태 및 리소스 ---
Print-Header '1. 시스템 기본 상태 및 리소스'

$os = $null
try {
    $os = Get-CimInstance Win32_OperatingSystem
    "운영체제: $($os.Caption) (빌드 $($os.BuildNumber))"
    "최근 재부팅 시각: $($os.LastBootUpTime.ToString($Fmt))"
    $up = (Get-Date) - $os.LastBootUpTime
    "서버 가동 시간:   $($up.Days)일 $($up.Hours)시간 $($up.Minutes)분"
} catch { Query-Failed "운영체제 정보 조회 실패: $_" }

# @ 시간이 어긋나면 로그 기간 판단과 인증서 검증이 틀어진다.
'시간 동기화(w32tm /query /status):'
try {
    $w32svc = Get-Service W32Time
    "  W32Time 서비스: $($w32svc.Status) (시작 유형 $($w32svc.StartType))"
    # * 서비스가 멈춰 있으면 w32tm 조회 자체가 실패한다. 수집 실패가 아니라 동기화 중지로 기록한다.
    if ($w32svc.Status -ne 'Running') { throw [System.OperationCanceledException]'W32Time 중지' }
    $w32 = Invoke-Native { w32tm /query /status }
    if ($LASTEXITCODE -ne 0) { Query-Failed "w32tm 조회 실패 (종료 코드 $LASTEXITCODE)" }
    $w32 | Where-Object { $_.Trim() } | ForEach-Object { "  $_" }
    # @ 시간 오차: 동기화 원본과 한 번 비교한다. 원본이 로컬 시계이거나 응답이 없으면 확인 불가다.
    $src = ((Invoke-Native { w32tm /query /source }) -join '').Trim() -replace ',0x[0-9a-fA-F]+$', ''
    $chart = try { Invoke-Native { w32tm /stripchart /computer:$src /samples:1 /dataonly } } catch { @() }
    $offset = $chart | ForEach-Object { if ($_ -match ',\s*([+-]\d+\.\d+)s') { $Matches[1] } } | Select-Object -First 1
    if ($offset) { "시간 오차(w32tm): ${offset}초 / 기준 $src" } else { "시간 오차: 확인 불가 (기준 '$src' 응답 없음)" }
} catch [System.OperationCanceledException] { '  시간 동기화: 안 됨 (W32Time 서비스 중지)' }
catch { Query-Failed "시간 동기화 조회 실패: $_" }
Separator

# @ 성능 이력: setup_tools.yml 이 만든 PerfMon 수집기(AI_Check, 5분 간격) 기록. 리눅스판 sar 일별 평균·최대에 대응한다.
# * 파일은 수집기를 시작할 때마다 새로 생긴다(AI_Check_00000N.blg). 폴더의 파일을 모두 읽어 점검 기간만 쓴다.
# * 기록 중인 파일은 수집기가 닫기 전에는 읽을 수 없다. 돌고 있으면 잠깐 멈춰 읽고, 정리·시작 스크립트로 바로 다시 켠다.
# *   (점검 시점에 이미 멈춰 있던 수집기는 켜지 않고 '수집 중지'로 보고한다)
$perf = @()
$perfFiles = @(Get-ChildItem 'C:\PerfLogs\AI_Check' -Filter 'AI_Check*.blg' -ErrorAction SilentlyContinue)
if (-not $perfFiles) { $perfNote = '성능 이력 수집기 없음: 기간 이력 확인 불가 (setup_tools.yml 로 배포)' }
else {
    $perfRunning = (logman query AI_Check) -match 'Status:\s+Running'
    if ($perfRunning) { logman stop AI_Check | Out-Null }
    try {
        $perf = @(foreach ($f in (Get-ChildItem 'C:\PerfLogs\AI_Check' -Filter 'AI_Check*.blg' | Sort-Object LastWriteTime)) {
            try { Import-Counter -Path $f.FullName -ErrorAction Stop | Where-Object { $_.Timestamp -ge $Since } } catch { }
        })
    } finally {
        if ($perfRunning) {
            if (Test-Path 'C:\Tools\ai_perflog_start.ps1') { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File 'C:\Tools\ai_perflog_start.ps1' | Out-Null }
            else { logman start AI_Check | Out-Null }
        }
    }
    $perfState = if (-not $perfRunning) { '수집 중지' } elseif ((logman query AI_Check) -match 'Status:\s+Running') { '수집 중' } else { '점검 후 재시작 실패' }
    if ($perfState -eq '점검 후 재시작 실패') { Query-Failed '성능 이력 수집기 재시작 실패' }
    $perfNote = "성능 이력: PerfMon 5분 간격, $perfState, 기간 내 $($perf.Count)건" + $(if ($perf) { " ($($perf[0].Timestamp.ToString($Fmt)) 부터)" } else { '' })
}
# @ 카운터 하나를 일별 평균·최대(발생 시각)로 묶는다. $Conv 로 값을 바꿀 수 있다.
function Perf-Daily([string]$Like, [scriptblock]$Conv = { param($v) $v }) {
    $perf | ForEach-Object {
        $t = $_.Timestamp
        $c = $_.CounterSamples | Where-Object { $_.Path -like $Like -and $_.Status -eq 0 } | Select-Object -First 1
        if ($c) { [pscustomobject]@{ D = $t.ToString('yyyy-MM-dd'); T = $t.ToString('HH:mm:ss'); V = [double](& $Conv $c.CookedValue) } }
    } | Group-Object D | Sort-Object Name | ForEach-Object {
        $top = $_.Group | Sort-Object V -Descending | Select-Object -First 1
        [pscustomobject]@{ D = $_.Name; Avg = ($_.Group | Measure-Object V -Average).Average; Max = $top.V; At = $top.T }
    }
}
function Perf-Print([string]$Title, $Rows, [double]$Warn, [string]$Mark, [string]$Unit = '%') {
    "  [최근 ${CheckDays}일 $Title (평균 / 최대)]"
    if (-not $Rows) { '  (기간 내 기록 없음)'; return }
    $Rows | ForEach-Object { '  {0}  평균 {1:N2}{4} / 최대 {2:N2}{4} ({3}){5}' -f $_.D, $_.Avg, $_.Max, $_.At, $Unit, $(if ($_.Max -gt $Warn) { "  [$Mark]" } else { '' }) }
}

'시스템 부하 (현재값 1초 간격 5회 + 기간 이력):'
"  ($perfNote)"
try {
    $cores = (Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors
    $samples = 1..5 | ForEach-Object {
        $cpu = (Get-CimInstance Win32_Processor | Measure-Object LoadPercentage -Average).Average
        $q = (Get-CimInstance Win32_PerfFormattedData_PerfOS_System).ProcessorQueueLength
        Start-Sleep -Seconds 1
        [pscustomobject]@{ Cpu = $cpu; Queue = $q }
    }
    "  논리 코어 수: $cores"
    "  CPU 사용률(%): " + (($samples | ForEach-Object Cpu) -join ', ')
    "  프로세서 대기열 길이: " + (($samples | ForEach-Object Queue) -join ', ') + "  (코어 수의 2배 이상이 지속되면 과부하)"
} catch { Query-Failed "CPU 부하 조회 실패: $_" }
if ($perf) {
    ''
    Perf-Print '일별 CPU 사용률 %' (Perf-Daily '*\processor(_total)\% processor time') 90 '경고 임계값 초과'
    Perf-Print '일별 프로세서 대기열' (Perf-Daily '*\system\processor queue length') (2 * $cores) '코어 수 2배 초과' ''
}
Separator

'메모리 사용량:'
try {
    $total = [double]$os.TotalVisibleMemorySize; $free = [double]$os.FreePhysicalMemory
    $pct = [math]::Round(100 * ($total - $free) / $total)
    $mark = if ($pct -ge $WarningThreshold) { '  [경고 임계값 초과]' } else { '' }
    "  현재 메모리 사용률: ${pct}% (전체 $([math]::Round($total/1MB,1))GB / 사용 가능 $([math]::Round($free/1MB,1))GB)$mark"
    $commitPct = [math]::Round(100 * ($os.TotalVirtualMemorySize - $os.FreeVirtualMemory) / $os.TotalVirtualMemorySize)
    "  커밋 사용률(물리+페이지 파일): ${commitPct}%"
    Get-CimInstance Win32_PageFileUsage | ForEach-Object {
        "  페이지 파일 $($_.Name): 할당 $($_.AllocatedBaseSize)MB / 현재 $($_.CurrentUsage)MB / 최대 $($_.PeakUsage)MB"
    }
} catch { Query-Failed "메모리 조회 실패: $_" }
if ($perf -and $os) {
    ''
    # * 사용률 = (전체 - 사용 가능) / 전체. 전체는 지금 값(물리 메모리)을 쓴다.
    $totalMB = [double]$os.TotalVisibleMemorySize / 1024
    Perf-Print '일별 메모리 사용률 %' (Perf-Daily '*\memory\available mbytes' { param($v) 100 * ($totalMB - $v) / $totalMB }) $WarningThreshold '경고 임계값 초과'
    Perf-Print '일별 커밋 사용률 %' (Perf-Daily '*\memory\% committed bytes in use') $WarningThreshold '경고 임계값 초과'
}
Separator

'디스크 사용량 (로컬 고정 디스크):'
$disks = $null
try {
    $disks = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3')
    '  드라이브  파일시스템  전체(GB)  여유(GB)  사용률'
    foreach ($d in $disks) {
        if (-not $d.Size) { continue }
        $p = [math]::Round(100 * ($d.Size - $d.FreeSpace) / $d.Size)
        $mark = if ($p -ge 90) { '  [위험]' } elseif ($p -ge $WarningThreshold) { '  [경고]' } else { '' }
        '  {0,-8}  {1,-10}  {2,8:N1}  {3,8:N1}  {4,5}%{5}' -f $d.DeviceID, $d.FileSystem, ($d.Size/1GB), ($d.FreeSpace/1GB), $p, $mark
    }
} catch { Query-Failed "디스크 조회 실패: $_" }

# ! --- 2. 프로세스 및 네트워크 상태 ---
Print-Header '2. 프로세스 및 네트워크 상태'

try {
    $procs = @(Get-Process)
    "총 프로세스 개수: $($procs.Count)"
    ''
    '메모리 사용 상위 15개 프로세스 (WorkingSet MB / 누적 CPU 초):'
    $procs | Sort-Object WorkingSet64 -Descending | Select-Object -First 15 | ForEach-Object {
        $cpuSec = if ($_.CPU) { [math]::Round($_.CPU) } else { 0 }
        '  {0,-30} PID {1,-7} {2,8:N0}MB {3,10}s' -f $_.ProcessName, $_.Id, ($_.WorkingSet64/1MB), $cpuSec
    }
} catch { Query-Failed "프로세스 조회 실패: $_" }
Separator

# @ 프로세스 이름별로 묶어 한 줄로 낸다. (리눅스판과 같은 방식)
$procName = @{}
try { Get-Process | ForEach-Object { $procName[[int]$_.Id] = $_.ProcessName } } catch { }
$portLines = @()
'리스닝 포트 (프로토콜 주소:포트 프로세스):'
try {
    $tcp = Get-NetTCPConnection -State Listen | ForEach-Object { [pscustomobject]@{ P = 'tcp'; A = $_.LocalAddress; Port = $_.LocalPort; Pid = $_.OwningProcess } }
    $udp = Get-NetUDPEndpoint | ForEach-Object { [pscustomobject]@{ P = 'udp'; A = $_.LocalAddress; Port = $_.LocalPort; Pid = $_.OwningProcess } }
    # * UDP 동적 포트(49152 이상)는 실행 때마다 바뀌어 비교 잡음이 되므로 뺀다.
    $portLines = @($tcp) + @($udp) | Where-Object { $_.P -eq 'tcp' -or $_.Port -lt 49152 } | ForEach-Object {
        $addr = if ($_.A -match ':') { "[$($_.A)]:$($_.Port)" } else { "$($_.A):$($_.Port)" }
        $name = if ($procName.ContainsKey([int]$_.Pid)) { $procName[[int]$_.Pid] } else { "pid$($_.Pid)" }
        [pscustomobject]@{ Key = "$($_.P) $addr"; Name = $name; P = $_.P; Port = $_.Port }
    } | Sort-Object P, Port, Key -Unique
    $portLines | ForEach-Object { '  {0,-32} {1}' -f $_.Key, $_.Name }
} catch { Query-Failed "포트 조회 실패: $_" }
Separator

# @ 자동 시작인데 멈춘 서비스. 종료 코드가 0이 아닌 것이 실제 실패다.
'자동 시작이지만 실행 중이 아닌 서비스 (종료 코드 0 이 아닌 것 먼저):'
try {
    $svc = @(Get-CimInstance Win32_Service -Filter "StartMode='Auto' AND State<>'Running'")
    if ($svc.Count -eq 0) { '  없음' }
    $svc | Sort-Object @{ e = { $_.ExitCode -eq 0 } }, Name | ForEach-Object {
        '  {0,-32} 종료코드 {1,-6} {2}' -f $_.Name, $_.ExitCode, $_.DisplayName
    }
} catch { Query-Failed "서비스 조회 실패: $_" }

# ! --- 3. 보안 및 이상 징후 점검 ---
Print-Header '3. 보안 및 이상 징후 점검'

# @ 임시 디렉토리: 디렉토리별 파일 수·크기, 점검 기간 안에 생긴 실행형 파일
'임시 디렉토리 현황:'
$tempDirs = @("$env:SystemRoot\Temp") + @(Get-ChildItem 'C:\Users' -Directory -ErrorAction SilentlyContinue |
    ForEach-Object { Join-Path $_.FullName 'AppData\Local\Temp' } | Where-Object { Test-Path $_ })
$execExt = '.exe', '.dll', '.ps1', '.bat', '.cmd', '.vbs', '.js', '.hta', '.scr', '.msi'
$recentExec = @()
foreach ($dir in $tempDirs) {
    try {
        $files = @(Get-ChildItem $dir -File -Recurse -Force -ErrorAction SilentlyContinue)
        $size = ($files | Measure-Object Length -Sum).Sum
        '  {0}: {1}개 / {2:N1}MB' -f $dir, $files.Count, ($size/1MB)
        # * 실행 중인 점검 스크립트 자신(임시 파일)은 뺀다.
        $recentExec += $files | Where-Object { $_.LastWriteTime -ge $Since -and $execExt -contains $_.Extension.ToLower() -and $_.FullName -ne $PSCommandPath }
    } catch { Query-Failed "임시 디렉토리 조회 실패 ${dir}: $_" }
}
''
"최근 ${CheckDays}일 임시 디렉토리에 생긴 실행형 파일 (최근 100건, 총 $($recentExec.Count)건):"
if ($recentExec.Count -eq 0) { '  없음' }
$recentExec | Sort-Object LastWriteTime -Descending | Select-Object -First 100 | ForEach-Object {
    '  {0}  {1,10:N0}B  {2}' -f $_.LastWriteTime.ToString($Fmt), $_.Length, $_.FullName
}
Separator

'로컬 계정:'
$users = @()
try {
    $users = @(Get-LocalUser)
    $users | ForEach-Object {
        $last = if ($_.LastLogon) { $_.LastLogon.ToString($Fmt) } else { '없음' }
        $pw = if ($_.PasswordLastSet) { $_.PasswordLastSet.ToString($Fmt) } else { '없음' }
        '  {0,-20} 활성 {1,-5} 마지막 로그온 {2,-19} 비밀번호 변경 {3,-19} 비밀번호 필요 {4}' -f $_.Name, $_.Enabled, $last, $pw, $_.PasswordRequired
    }
} catch { Query-Failed "로컬 계정 조회 실패: $_" }
''
$admins = @()
foreach ($g in 'Administrators', 'Remote Desktop Users') {
    "$g 그룹 구성원:"
    try {
        $m = @(Get-LocalGroupMember -SID $(if ($g -eq 'Administrators') { 'S-1-5-32-544' } else { 'S-1-5-32-555' }))
        if ($g -eq 'Administrators') { $admins = $m }
        if ($m.Count -eq 0) { '  없음' }
        $m | ForEach-Object { "  $($_.Name) ($($_.ObjectClass), $($_.PrincipalSource))" }
    } catch { Query-Failed "$g 그룹 조회 실패: $_" }
}
Separator

'보안 업데이트 / 백신:'
try {
    $hf = @(Get-HotFix | Where-Object InstalledOn | Sort-Object InstalledOn -Descending)
    if ($hf.Count) { "  마지막 업데이트 설치: $($hf[0].InstalledOn.ToString('yyyy-MM-dd')) ($($hf[0].HotFixID)), 최근 5건: " + (($hf | Select-Object -First 5 | ForEach-Object HotFixID) -join ', ') }
    else { '  설치 기록 없음' }
} catch { Query-Failed "업데이트 기록 조회 실패: $_" }
if (Get-Command Get-MpComputerStatus -ErrorAction SilentlyContinue) {
    try {
        $mp = Get-MpComputerStatus
        "  Defender 실시간 보호: $($mp.RealTimeProtectionEnabled), 백신 정의 갱신: $($mp.AntivirusSignatureLastUpdated.ToString($Fmt))"
    } catch { "  Defender 상태 확인 불가: $($_.Exception.Message)" }
} else { '  Defender 모듈 없음 (다른 백신 사용 여부는 수집하지 않음)' }

# ! --- 4. 로그 및 이벤트 분석 ---
Print-Header '4. 로그 및 이벤트 분석'

# @ 재부팅·종료 관련 이벤트: 6005 시작, 6006 정상 종료, 6008 비정상 종료, 41 전원 손실, 1074 종료 요청자
"최근 ${CheckDays}일 재부팅/종료 이벤트 (최근 30건):"
try {
    $boot = Get-Events @{ LogName = 'System'; Id = 41, 1074, 6005, 6006, 6008; StartTime = $Since } 200
    if ($boot.Count -eq 0) { '  없음' }
    $boot | Select-Object -First 30 | ForEach-Object { '  ' + (Event-Line $_) }
} catch { Query-Failed "재부팅 이벤트 조회 실패: $_" }
Separator

# @ 리눅스판의 커널 경고 자리에 System 로그 경고를 묶어 낸다.
"최근 ${CheckDays}일 System 로그 경고 요약 (같은 메시지 묶음, 숫자는 #, 많은 순 20종):"
try {
    $warn = Get-Events @{ LogName = 'System'; Level = 3; StartTime = $Since } 5000
    Group-Count ($warn | ForEach-Object { Event-Key $_ }) 20
} catch { Query-Failed "System 경고 로그 조회 실패: $_" }
Separator

# @ 기간이 길어 원문만으로는 분량이 넘치므로, 같은 메시지를 묶은 요약과 최근 원문을 함께 낸다.
$errors = @()
try {
    $errors = @(Get-Events @{ LogName = 'System', 'Application'; Level = 1, 2; StartTime = $Since } 5000 | Sort-Object TimeCreated -Descending)
} catch { Query-Failed "시스템 오류 로그 조회 실패: $_" }
"최근 ${CheckDays}일 시스템 오류 이상 로그 요약 (System·Application 치명/오류, 같은 메시지 묶음, 숫자는 #, 많은 순 50종):"
Group-Count ($errors | ForEach-Object { Event-Key $_ }) 50
''
"최근 ${CheckDays}일 시스템 오류 이상 로그 원문 (최근 50건):"
$errors | Select-Object -First 50 | ForEach-Object { '  ' + (Event-Line $_) }
Separator

# @ 로그인 성공: 4624 중 사람이 관여하는 유형만 (2 대화형, 3 네트워크, 7 잠금해제, 10 원격데스크톱, 11 캐시)
# * 컴퓨터 계정($)과 익명 로그온은 제외한다.
$logonTypes = @{ '2' = '대화형'; '3' = '네트워크'; '7' = '잠금해제'; '10' = '원격데스크톱'; '11' = '캐시' }
"최근 ${CheckDays}일 성공한 로그인:"
try {
    $ok = Get-Events @{ LogName = 'Security'; Id = 4624; StartTime = $Since } 20000 | ForEach-Object {
        $p = $_.Properties
        [pscustomobject]@{ T = $_.TimeCreated; User = "$($p[6].Value)\$($p[5].Value)"; Type = "$($p[8].Value)"; Ip = "$($p[18].Value)" }
    } | Where-Object { $logonTypes.ContainsKey($_.Type) -and $_.User -notmatch '\$$' -and $_.User -notmatch 'ANONYMOUS LOGON' }
    '  [계정 / 유형 / 접속지별 건수]'
    Group-Count ($ok | ForEach-Object { "$($_.User) $($logonTypes[$_.Type]) $($_.Ip)" }) 30
    '  [최근 50건]'
    $ok | Select-Object -First 50 | ForEach-Object { '  {0} {1} {2} {3}' -f $_.T.ToString($Fmt), $_.User, $logonTypes[$_.Type], $_.Ip }
} catch { Query-Failed "로그인 성공 기록 조회 실패: $_" }
''

# @ 로그인 실패: 4625 (SSH·원격데스크톱·네트워크 공통). 시도 1회당 1건.
$failCount = $null
try {
    $fail = @(Get-Events @{ LogName = 'Security'; Id = 4625; StartTime = $Since } 20000)
    $failCount = $fail.Count
    "최근 ${CheckDays}일 로그인 실패 건수(4625): $failCount"
    if ($failCount) {
        '  [계정 / 접속지별 건수, 상위 20]'
        Group-Count ($fail | ForEach-Object { "$($_.Properties[6].Value)\$($_.Properties[5].Value) $($_.Properties[19].Value)" }) 20
    }
} catch { Query-Failed "로그인 실패 기록 조회 실패: $_"; '로그인 실패 건수: 확인 불가' }
''

# ! --- 5. 하드웨어 상태 ---
# @ 수정 가능한 하드웨어 오류는 추세가 중요해 점검 기간과 별도로 90일을 본다.
Print-Header '5. 하드웨어 상태'
$HwDays = 90
$HwSince = (Get-Date).AddDays(-$HwDays)
$hwErrCount = $null
$whPeriod = $null
$isVm = $false
try {
    $cs = Get-CimInstance Win32_ComputerSystem
    $bios = Get-CimInstance Win32_BIOS
    $isVm = "$($cs.Manufacturer) $($cs.Model)" -match 'Virtual|VMware|KVM|QEMU|Xen|HVM'
    "장비: $($cs.Manufacturer) / $($cs.Model)"
    "BIOS: $($bios.SMBIOSBIOSVersion) ($(if ($bios.ReleaseDate) { $bios.ReleaseDate.ToString('yyyy-MM-dd') }))"
    "가상 머신: $(if ($isVm) { '예 (하드웨어 항목 해당 없음)' } else { '아니오 (물리 장비)' })"
} catch { Query-Failed "장비 정보 조회 실패: $_" }

if (-not $isVm) {
    ''
    # * WHEA 메시지는 둘째 줄 이후에 구성 요소(메모리·프로세서·PCIe)가 있어 함께 읽는다.
    "WHEA 하드웨어 오류 (최근 ${HwDays}일, 수정된 오류 포함):"
    try {
        $wh = @(Get-Events @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WHEA-Logger'; StartTime = $HwSince } 5000)
        $whPeriod = @($wh | Where-Object { $_.TimeCreated -ge $Since })
        "  ${HwDays}일 합계 $($wh.Count)건 / 점검 기간(${CheckDays}일) $($whPeriod.Count)건"
        if ($wh.Count) {
            '  [ID / 구성 요소 / 오류 유형별 건수]'
            Group-Count ($wh | ForEach-Object {
                $lines = $_.Message -split "`r?`n" | Where-Object { $_ -match '[:：]' } | ForEach-Object { $_.Trim() }
                "ID $($_.Id) " + ($lines -join ', ')
            }) 10
            '  [월별 건수]'
            $wh | Group-Object { $_.TimeCreated.ToString('yyyy-MM') } | Sort-Object Name | ForEach-Object { "    $($_.Name): $($_.Count)건" }
            "  마지막 발생: $($wh[0].TimeCreated.ToString($Fmt))"
            # @ 위치 값(Node/Card/Module)이 기록된 최근 이벤트. 슬롯 이름 대응은 보드마다 다르다.
            $loc = $wh | Where-Object { $_.Id -in 19, 23, 47 } | ForEach-Object {
                $d = @{}; ([xml]$_.ToXml()).Event.EventData.Data | ForEach-Object { $d[$_.Name] = "$($_.'#text')" }
                if ($d['Card'] -and ($d['Node'] -ne '0x0' -or $d['Card'] -ne '0x0' -or $d['Module'] -ne '0x0')) {
                    "  위치 기록 최근 이벤트: $($_.TimeCreated.ToString($Fmt)) ID $($_.Id) Node=$($d['Node']) Card=$($d['Card']) Module=$($d['Module']) Bank=$($d['Bank']) Rank=$($d['RankNumber'])"
                }
            } | Select-Object -First 1
            if ($loc) { $loc } else { '  위치 기록 이벤트 없음' }
        }
    } catch { Query-Failed "WHEA 조회 실패: $_" }
    ''
    '메모리 모듈:'
    try {
        Get-CimInstance Win32_PhysicalMemory | ForEach-Object { '  {0} / {1} {2}GB {3}MHz {4}' -f $_.DeviceLocator, $_.BankLabel, ($_.Capacity / 1GB), $_.Speed, "$($_.PartNumber)".Trim() }
    } catch { Query-Failed "메모리 모듈 조회 실패: $_" }
    ''
    # @ RAID 컨트롤러는 제조사마다 관리 프로그램·도구가 달라 세 경로로 본다.
    # *   ① 컨트롤러 드라이버의 System 로그 (제조사 무관)  ② 관리 프로그램의 Application 로그  ③ 설치된 관리 도구(CLI)
    $raidPeriod = 0
    'RAID/스토리지 컨트롤러:'
    $ctrls = @()
    try {
        $ctrls = @(Get-CimInstance Win32_SCSIController | Where-Object { $_.Name -notmatch 'Storage Spaces|iSCSI|Hyper-V|Virtual' })
        if ($ctrls.Count -eq 0) { '  없음' }
        $ctrls | ForEach-Object { '  {0} (제조사 {1}, 드라이버 {2}, 상태 {3})' -f $_.Name, $_.Manufacturer, $_.DriverName, $_.Status }
    } catch { Query-Failed "컨트롤러 조회 실패: $_" }
    ''
    "컨트롤러 드라이버 System 로그 (최근 ${HwDays}일 경고 이상):"
    $drivers = @($ctrls | ForEach-Object DriverName | Where-Object { $_ } | Sort-Object -Unique |
        Where-Object { Get-WinEvent -ListProvider $_ -ErrorAction SilentlyContinue })
    if ($drivers.Count -eq 0) { '  조회할 드라이버 이벤트 출처 없음' }
    else {
        try {
            $dl = @(Get-Events @{ LogName = 'System'; ProviderName = $drivers; Level = 1, 2, 3; StartTime = $HwSince } 2000)
            $raidPeriod += @($dl | Where-Object { $_.TimeCreated -ge $Since }).Count
            "  대상 드라이버: $($drivers -join ', ') / ${HwDays}일 $($dl.Count)건"
            Group-Count ($dl | ForEach-Object { Event-Key $_ }) 10
        } catch { Query-Failed "컨트롤러 드라이버 로그 조회 실패: $_" }
    }
    ''
    # * 출처 이름은 관리 프로그램·버전마다 달라 알려진 이름과 패턴을 함께 쓴다.
    "RAID 관리 프로그램 이벤트 (Application, 최근 ${HwDays}일 경고 이상):"
    $mgmtPattern = 'MR_MONITOR|Server Administrator|RAID|Array|maxView|Adaptec|IAStor|Storage Manager'
    $mgmtFound = $false
    try {
        $app = @(Get-Events @{ LogName = 'Application'; Level = 1, 2, 3; StartTime = $HwSince } 20000 | Where-Object { $_.ProviderName -match $mgmtPattern })
        $mgmtFound = $app.Count -gt 0 -or [bool](Get-WinEvent -ListProvider MR_MONITOR, 'Server Administrator' -ErrorAction SilentlyContinue)
        $raidPeriod += @($app | Where-Object { $_.TimeCreated -ge $Since }).Count
        if ($app.Count -eq 0) { '  없음' }
        $app | Group-Object ProviderName, Id | Sort-Object Count -Descending | Select-Object -First 15 | ForEach-Object {
            $last = $_.Group[0]
            $lines = $last.Message -split "`r?`n" | Where-Object { $_.Trim() }
            $text = $lines | Where-Object { $_ -match 'Controller' } | Select-Object -First 1
            if (-not $text) { $text = $lines | Select-Object -First 1 }
            '  {0,4}건 {1} 마지막 {2} {3}' -f $_.Count, $_.Name, $last.TimeCreated.ToString($Fmt), "$text".Trim()
        }
    } catch { Query-Failed "RAID 관리 프로그램 이벤트 조회 실패: $_" }
    ''
    'RAID 관리 도구(CLI):'
    $toolNames = 'storcli64.exe', 'storcli.exe', 'perccli64.exe', 'perccli.exe', 'arcconf.exe', 'ssacli.exe'
    $tool = $toolNames | ForEach-Object { (Get-Command $_ -ErrorAction SilentlyContinue).Source } | Select-Object -First 1
    if (-not $tool) {
        $tool = Get-ChildItem 'C:\Program Files', 'C:\Program Files (x86)' -Recurse -Depth 3 -File -Include $toolNames -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty FullName
    }
    if ($tool) {
        "  도구: $tool"
        try {
            $leaf = (Split-Path $tool -Leaf).ToLower()
            if ($leaf -like 'storcli*' -or $leaf -like 'perccli*') {
                # * 표의 데이터 줄만 남긴다: 컨트롤러 이름, 가상 디스크(DG/VD), 물리 디스크(EID:Slt), 인클로저, 배터리(BBU)·CacheVault
                Invoke-Native { & $tool /call show } | Where-Object {
                    $_ -match '^(Controller|Product Name) = ' -or $_ -match '^\d+/\d+\s+RAID' -or $_ -match '^\d+:\d+\s+\d+\s+\S+' -or $_ -match '^\d+\s+[A-Za-z]+\s+\d+\s+\d+\s'
                } | Select-Object -First 60 | ForEach-Object { "  $($_.TrimEnd())" }
                Invoke-Native { & $tool /call/bbu show; & $tool /call/cv show } |
                    Where-Object { $_ -match 'absent|Optimal|Degraded|Failed|Charging|Learn|Missing|Bad|Replace' -and $_ -notmatch '^(Status|Description) = ' } |
                    Select-Object -First 10 | ForEach-Object { "  배터리/CV: $($_.Trim())" }
            } else {
                $toolOut = Invoke-Native {
                    if ($leaf -eq 'arcconf.exe') { & $tool getconfig 1 AD } else { & $tool ctrl all show status }
                }
                $toolOut | Where-Object { $_ -match 'Status|State|Degrad|Offline|Fail|Battery|Defunct' } | Select-Object -First 30 | ForEach-Object { "  $($_.Trim())" }
            }
        } catch { Query-Failed "RAID 관리 도구 실행 실패: $_" }
    } elseif ($ctrls | Where-Object { $_.Name -match 'RAID|SAS|MegaRAID|PERC|Smart Array|Adaptec|RMS' }) {
        if ($mgmtFound) { '  없음 (관리 프로그램 이벤트로만 확인)' }
        else { '  관리 프로그램·도구 모두 없음: 개별 디스크·배터리·어레이 상태 확인 불가' }
    } else { '  해당 없음 (하드웨어 RAID 컨트롤러 없음)' }
    ''
    '디스크 상태 (RAID 컨트롤러 뒤의 디스크는 가상 디스크로 보인다):'
    try {
        Get-PhysicalDisk | Sort-Object DeviceId | ForEach-Object { '  {0} {1} {2:N0}GB Health={3} Op={4}' -f $_.DeviceId, $_.FriendlyName, ($_.Size / 1GB), $_.HealthStatus, ($_.OperationalStatus -join '/') }
    } catch { Query-Failed "디스크 상태 조회 실패: $_" }
    ''
    # @ SMART: 리눅스판과 같은 smartctl 로 같은 값(판정, 재할당·대기·수정불가 섹터, NVMe 경고·마모)을 낸다.
    '디스크 SMART:'
    $smartctl = @((Get-Command smartctl.exe -ErrorAction SilentlyContinue).Source, "$env:ProgramFiles\smartmontools\bin\smartctl.exe") |
        Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
    if ($smartctl) {
        try {
            foreach ($line in (Invoke-Native { & $smartctl --scan })) {
                if ($line -notmatch '^(\S+)\s+-d\s+(\S+)') { continue }
                $dev = $Matches[1]; $dtype = $Matches[2]
                $out = Invoke-Native { & $smartctl -H -i -A -d $dtype $dev }
                $model = $out | Where-Object { $_ -match '^(Device Model|Model Number|Product):' } | Select-Object -First 1
                $health = $out | Where-Object { $_ -match 'overall-health|SMART Health Status' } | Select-Object -First 1
                $attrs = foreach ($o in $out) {
                    $f = -split $o
                    if ($f.Count -ge 10 -and $f[0] -in '5', '187', '197', '198') { "$($f[1])=$($f[9])" }
                    elseif ($o -match '^(Critical Warning|Media and Data Integrity Errors|Percentage Used|Elements in grown defect list):\s*(.+)$') { "$($Matches[1])=$($Matches[2].Trim())" }
                }
                $model = if ($model) { ($model -split ':', 2)[1].Trim() } else { '모델 확인 불가' }
                $health = if ($health) { ($health -split ':', 2)[1].Trim() } else { '판정 없음(미지원)' }
                "  $dev ($dtype) ${model}: $health $($attrs -join ' ')"
            }
        } catch { Query-Failed "SMART 조회 실패: $_" }
    } else { '  smartctl 미설치: 디스크 상태 확인 불가' }
    if ($null -ne $whPeriod) { $hwErrCount = $whPeriod.Count + $raidPeriod }
} else { $hwErrCount = 0 }

# ! --- 6. 운영 상태 추가 점검 ---
# * 리눅스판과 같은 항목을 같은 순서로 본다: 재부팅 필요, NIC 오류, 자동 실행, 감사 정책, 계정·그룹 변경
# * 서버에 새 로그를 남기지 않는 조회만 쓴다.
Print-Header '6. 운영 상태 추가 점검'

# @ 재부팅 필요: Windows Update·구성 요소 서비스가 남기는 표식 키. PendingFileRenameOperations 는 일상적으로 남아 보지 않는다.
$rebootReq = $null
try {
    $reasons = @()
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $reasons += 'Windows Update' }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $reasons += '구성 요소 서비스(CBS)' }
    $rebootReq = if ($reasons) { 'yes' } else { 'no' }
    "재부팅 필요: $(if ($reasons) { "예 ($($reasons -join ', '))" } else { '아니오' })"
} catch { Query-Failed "재부팅 필요 여부 조회 실패: $_" }
''

'네트워크 인터페이스 오류 (어댑터 시작 이후 누적):'
$nicErr = $null
try {
    $nicErr = 0
    foreach ($a in @(Get-NetAdapter -Physical)) {
        $st = Get-NetAdapterStatistics -Name $a.Name -ErrorAction SilentlyContinue
        if (-not $st) { "  $($a.Name) 상태 $($a.Status) 통계 없음"; continue }
        '  {0} 상태 {1} 속도 {2} 수신오류 {3} 송신오류 {4} 수신버림 {5} 송신버림 {6}' -f $a.Name, $a.Status, $a.LinkSpeed,
            $st.ReceivedPacketErrors, $st.OutboundPacketErrors, $st.ReceivedDiscardedPackets, $st.OutboundDiscardedPackets
        $nicErr += [int64]$st.ReceivedPacketErrors + [int64]$st.OutboundPacketErrors
    }
} catch { Query-Failed "NIC 통계 조회 실패: $_"; $nicErr = $null }
''

# @ 자동 실행: autorunsc 로 부팅·로그온·서비스·예약 작업 등 자동 실행 항목을 본다. Microsoft 서명 항목은 뺀다.
# * 실행 인자에 비밀값이 있을 수 있어 Launch String 대신 실행 파일 경로만 낸다.
'자동 실행 항목 (autorunsc, Microsoft 서명 항목 제외):'
$autorunSnap = $null
$arc = 'C:\Tools\autorunsc64.exe', 'C:\Tools\autorunsc.exe' | Where-Object { Test-Path $_ } | Select-Object -First 1
if ($arc) {
    $arcOut = [IO.Path]::GetTempFileName(); $arcCon = [IO.Path]::GetTempFileName()
    try {
        # * 콘솔 출력은 따로 버린다. (그대로 두면 깨진 문자가 보고서에 섞인다)
        $p = Start-Process -FilePath $arc -ArgumentList '-accepteula', '-nobanner', '-a', '*', '-c', '-m', '-s', '-o', "`"$arcOut`"", '*' -NoNewWindow -PassThru -RedirectStandardOutput $arcCon
        if (-not $p.WaitForExit(240000)) { $p.Kill(); throw 'autorunsc 시간 초과(240초)' }
        # * 출력 파일 인코딩이 버전마다 달라 UTF-16 여부를 바이트로 판단한다.
        $bytes = [IO.File]::ReadAllBytes($arcOut)
        if ($bytes.Length -eq 0) { throw "autorunsc 출력 없음 (종료 코드 $($p.ExitCode))" }
        $enc = if ($bytes.Length -gt 1 -and ($bytes[1] -eq 0 -or ($bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE))) { [Text.Encoding]::Unicode } else { [Text.Encoding]::UTF8 }
        # * Known DLLs 의 File not found 는 64비트 Windows 에 늘 있는 항목이라 뺀다. 위치만 다른 같은 항목은 한 번만 낸다.
        $rows = @($enc.GetString($bytes).TrimStart([char]0xFEFF) | ConvertFrom-Csv |
            Where-Object { $_.Entry -and -not ($_.Category -eq 'Known DLLs' -and $_.'Image Path' -like 'File not found*') } |
            Sort-Object Category, Entry, 'Image Path' -Unique)
        "  $($rows.Count)개"
        $rows | Select-Object -First 150 | ForEach-Object {
            '  [{0}] {1} | 서명 {2} | {3}' -f $_.Category, $_.Entry, $(if ($_.Signer) { $_.Signer } else { '없음' }), $_.'Image Path'
        }
        $autorunSnap = @($rows | ForEach-Object { "autorun $($_.Category) $($_.Entry)" } | Sort-Object -Unique)
    } catch { Query-Failed "자동 실행 항목 조회 실패: $_" }
    finally { Remove-Item $arcOut, $arcCon -ErrorAction SilentlyContinue }
} else { '  autorunsc 없음: 자동 실행 항목 확인 불가 (setup_tools.yml 로 배포)' }
''

# @ 감사 정책: 로그인·계정 변경 이벤트가 남는 전제다. 표시 이름이 OS 언어를 따라 바뀌어 하위 범주 GUID 로 찾는다.
'감사 정책:'
$auditSnap = $null
try {
    $want = [ordered]@{
        '{0CCE9215-69AE-11D9-BED3-505054503030}' = '로그온'
        '{0CCE9235-69AE-11D9-BED3-505054503030}' = '사용자 계정 관리'
        '{0CCE9237-69AE-11D9-BED3-505054503030}' = '보안 그룹 관리'
        '{0CCE9211-69AE-11D9-BED3-505054503030}' = '보안 시스템 확장'
        '{0CCE9227-69AE-11D9-BED3-505054503030}' = '기타 개체 액세스'
        '{0CCE921D-69AE-11D9-BED3-505054503030}' = '파일 시스템'
    }
    $ap = Invoke-Native { auditpol /get /category:* /r } | Where-Object { $_ -match '\{[0-9A-Fa-f-]{36}\}' } |
        ConvertFrom-Csv -Header Machine, Target, Sub, Guid, Inclusion, Exclusion
    $auditSnap = @()
    foreach ($g in $want.Keys) {
        $r = $ap | Where-Object { $_.Guid -eq $g } | Select-Object -First 1
        $v = if ($r) { $r.Inclusion } else { '확인 불가' }
        "  $($want[$g]): $v"
        $auditSnap += "audit $($want[$g]) $v"
    }
} catch { Query-Failed "감사 정책 조회 실패: $_" }
''

# @ 설정 변경 감사 기록: 리눅스판 auditd 규칙(ai_*)에 대응한다. 서비스 설치, 예약 작업 변경, sshd_config 쓰기(setup_tools.yml 이 SACL 설정).
# * 7045 는 감사 정책과 무관하게 System 로그에 남는다.
$cfgLabel = @{ 4697 = '서비스 설치'; 7045 = '서비스 설치'; 4698 = '예약 작업 등록'; 4699 = '예약 작업 삭제'; 4702 = '예약 작업 변경'; 4663 = 'sshd_config 쓰기' }
"최근 ${CheckDays}일 설정 변경 감사 기록 (서비스 설치 4697·7045, 예약 작업 4698·4699·4702, sshd_config 4663):"
$cfgChg = $null
try {
    $ev = @(Get-Events @{ LogName = 'Security'; Id = 4697, 4698, 4699, 4702, 4663; StartTime = $Since } 5000) +
          @(Get-Events @{ LogName = 'System'; Id = 7045; StartTime = $Since } 500)
    $rows = foreach ($e in $ev) {
        $d = @{}; ([xml]$e.ToXml()).Event.EventData.Data | ForEach-Object { $d[$_.Name] = "$($_.'#text')" }
        if ($e.Id -eq 4663 -and $d['ObjectName'] -notmatch 'sshd_config') { continue }
        $target = @($d['ServiceName'], $d['TaskName'], $d['ObjectName']) | Where-Object { $_ } | Select-Object -First 1
        $who = if ($d['SubjectUserName']) { "$($d['SubjectDomainName'])\$($d['SubjectUserName'])" } else { '-' }
        [pscustomobject]@{ T = $e.TimeCreated; Line = '  {0} {1} {2} 실행 {3}' -f $e.TimeCreated.ToString($Fmt), $cfgLabel[$e.Id], $target, $who }
    }
    $rows = @($rows | Sort-Object T)
    $cfgChg = $rows.Count
    "  ${cfgChg}건"
    $rows | Select-Object -Last 30 | ForEach-Object Line
} catch { Query-Failed "설정 변경 기록 조회 실패: $_" }
''

# @ 계정·그룹 변경: Security 로그의 계정 관리 이벤트. 리눅스판의 useradd·passwd 등 명령 기록에 대응한다.
$acctLabel = @{ 4720 = '계정 생성'; 4722 = '계정 활성화'; 4723 = '비밀번호 변경'; 4724 = '비밀번호 재설정'; 4725 = '계정 비활성화'
    4726 = '계정 삭제'; 4738 = '계정 속성 변경'; 4732 = '로컬 그룹 구성원 추가'; 4733 = '로컬 그룹 구성원 제거' }
"최근 ${CheckDays}일 계정·그룹 변경 기록 (Security $(($acctLabel.Keys | Sort-Object) -join ', ')):"
$acctChg = $null
try {
    $ac = @(Get-Events @{ LogName = 'Security'; Id = [int[]]$acctLabel.Keys; StartTime = $Since } 2000)
    $acctChg = $ac.Count
    "  ${acctChg}건"
    $ac | Select-Object -First 30 | ForEach-Object {
        $d = @{}; ([xml]$_.ToXml()).Event.EventData.Data | ForEach-Object { $d[$_.Name] = "$($_.'#text')" }
        $member = if ($d['MemberSid']) { " 구성원 $($d['MemberSid'])" } else { '' }
        '  {0} {1} 대상 {2}\{3}{4} 실행 {5}\{6}' -f $_.TimeCreated.ToString($Fmt), $acctLabel[$_.Id], $d['TargetDomainName'], $d['TargetUserName'], $member, $d['SubjectDomainName'], $d['SubjectUserName']
    }
} catch { Query-Failed "계정 변경 기록 조회 실패: $_" }
''

# ! --- 7. 비교용 SNAPSHOT ---
# @ compare.py가 지난 점검과 비교하는 값. 한 줄에 "키 값" 형식
# @ 키: disk port user sudo boot sshfail hwerr(점검 기간 WHEA+RAID 경고) reboot nicerr autorun audit acctchg cfgchg
'### SNAPSHOT ###'
if ($disks) { $disks | Where-Object Size | ForEach-Object { "disk $($_.DeviceID) $([math]::Round(100 * ($_.Size - $_.FreeSpace) / $_.Size))" } }
else { Query-Failed '디스크 스냅샷 조회 실패'; 'SNAPSHOT_FIELD_FAILED disk' }
if ($portLines) { $portLines | ForEach-Object { "port $($_.Key)" } | Sort-Object -Unique }
else { Query-Failed '포트 스냅샷 조회 실패'; 'SNAPSHOT_FIELD_FAILED port' }
if ($users) { $users | ForEach-Object { "user $($_.Name)" + $(if (-not $_.Enabled) { ' (비활성)' } else { '' }) } }
else { Query-Failed '계정 스냅샷 조회 실패'; 'SNAPSHOT_FIELD_FAILED user' }
if ($admins) { $admins | ForEach-Object { "sudo Administrators $($_.Name)" } | Sort-Object -Unique }
else { Query-Failed '관리자 그룹 스냅샷 조회 실패'; 'SNAPSHOT_FIELD_FAILED sudo' }
if ($os) { "boot $($os.LastBootUpTime.ToString($Fmt))" }
else { Query-Failed '부팅 시각 조회 실패'; 'SNAPSHOT_FIELD_FAILED boot' }
if ($null -ne $failCount) { "sshfail $failCount" } else { 'SNAPSHOT_FIELD_FAILED sshfail' }
if ($null -ne $hwErrCount) { "hwerr $hwErrCount" } else { 'SNAPSHOT_FIELD_FAILED hwerr' }
if ($rebootReq) { "reboot $rebootReq" } else { 'SNAPSHOT_FIELD_FAILED reboot' }
if ($null -ne $nicErr) { "nicerr $nicErr" } else { 'SNAPSHOT_FIELD_FAILED nicerr' }
if ($null -ne $autorunSnap) { $autorunSnap } else { 'SNAPSHOT_FIELD_FAILED autorun' }
if ($null -ne $auditSnap) { $auditSnap } else { 'SNAPSHOT_FIELD_FAILED audit' }
if ($null -ne $acctChg) { "acctchg $acctChg" } else { 'SNAPSHOT_FIELD_FAILED acctchg' }
if ($null -ne $cfgChg) { "cfgchg $cfgChg" } else { 'SNAPSHOT_FIELD_FAILED cfgchg' }
'### END SNAPSHOT ###'
''

# ! --- 8. SSH 접속 성공 원본 ---
# @ compare.py 가 Ansible 서버 접속을 Ansible 실행 시각·키와 대조하는 데 쓴다. 분석(AI) 입력에서는 빠진다.
# @ 한 줄: 시각 계정 접속지 인증방식 키지문(없으면 -). 그 밖의 접속지는 "count 접속지 건수". 4624 는 SSH 접속지가 '-'로 남아 OpenSSH 로그를 쓴다.
'### SSH_ACCEPTED ###'
try {
    $others = @{}
    Get-Events @{ LogName = 'OpenSSH/Operational'; StartTime = $Since } 20000 | Sort-Object TimeCreated | ForEach-Object {
        if ($_.Message -match 'Accepted (\S+) for (\S+) from (\S+) port \d+') {
            $method = $Matches[1]; $user = $Matches[2]; $ip = $Matches[3]
            $fp = if ($_.Message -match '(SHA256:\S+)') { $Matches[1] } else { '-' }
            if ($AnsibleIp -and $ip -ne $AnsibleIp -and -not ($fp -ne '-' -and (-split $AnsibleKeys) -contains $fp)) { $others[$ip] = 1 + $others[$ip]; return }
            "$($_.TimeCreated.ToString('yyyy-MM-ddTHH:mm:sszzz')) $user $ip $method $fp"
        }
    } | Select-Object -Last 3000
    $others.Keys | ForEach-Object { "count $_ $($others[$_])" }
} catch { }
'### END SSH_ACCEPTED ###'
''
'================================================='
'보고서 생성이 완료되었습니다.'
'================================================='

# 수집 완전성은 표식과 종료 코드로 함께 전달한다.
"### COLLECTION_ERRORS $($script:CheckErrors) ###"
exit $(if ($script:CheckErrors -eq 0) { 0 } else { 1 })
