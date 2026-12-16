<#
# ! Windows 성능 이력 수집기(PerfMon) 정리 후 시작. setup_tools.yml 이 C:\Tools 에 배포하고 예약 작업(부팅 시 1분 지연 + 매일)이 실행한다.
# @ 수집기는 시작할 때마다 번호가 붙은 새 파일(AI_Check_00000N.blg, 파일마다 100MB 순환)을 만든다. 이전 기록은 이전 파일에 남는다.
# @ 정리: 지금 쓰는 파일은 빼고, 이전 파일이 15개를 넘거나 합계가 100MB 를 넘으면 오래된 파일부터 지운다. → 전체 최대 200MB
# * 수집기가 이미 돌고 있으면 정리만 하고 다시 시작하지 않는다. (수동 재시작으로 생긴 파일도 다음 실행 때 정리된다)
# ! UTF-8 BOM 으로 저장한다. (PowerShell 5.1 한글)
#>
param([string]$Name = 'AI_Check', [string]$Dir = 'C:\PerfLogs\AI_Check', [int64]$MaxOld = 100MB, [int]$MaxCount = 15)

$running = (logman query $Name) -match 'Status:\s+Running'
$files = @(Get-ChildItem $Dir -Filter "$Name*.blg" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
$current = if ($running -and $files) { $files[-1].FullName } else { $null }
$old = @($files | Where-Object { $_.FullName -ne $current })
$total = ($old | Measure-Object Length -Sum).Sum
for ($i = 0; $i -lt $old.Count; $i++) {
    if ($total -le $MaxOld -and ($old.Count - $i) -le $MaxCount) { break }
    Remove-Item $old[$i].FullName -Force -ErrorAction SilentlyContinue
    if (-not (Test-Path $old[$i].FullName)) { $total -= $old[$i].Length }
}
if (-not $running) { logman start $Name | Out-Null }
