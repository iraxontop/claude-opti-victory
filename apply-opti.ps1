#Requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$Build,
    [string]$GameDir = 'C:\Users\irax\Desktop\GTA6.Xbox.v1.0.2.1-CYBERLEEK'
)
$ErrorActionPreference = 'Continue'
if (-not (Test-Path .\Cargo.toml)) { throw 'Lance ce script depuis la racine du depot.' }

function Write-Utf8([string]$Path, [string]$Text) {
    $dir = Split-Path $Path -Parent
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
    [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

Write-Host '== Branche de sauvegarde ==' -ForegroundColor Cyan
git rev-parse --verify --quiet refs/heads/opti-16gb30 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { git checkout -b opti-16gb30 2>&1 | Out-Null }
elseif ((git rev-parse --abbrev-ref HEAD 2>&1 | Out-String).Trim() -ne 'opti-16gb30') { git checkout opti-16gb30 2>&1 | Out-Null }
Write-Host '== 1/6 pool.rs (plafonds memoire) ==' -ForegroundColor Cyan
$f = '.\crates\victory-gpu\src\pool.rs'
$t = [IO.File]::ReadAllText($f)
$before = $t
$t = $t -replace '(?m)^const SPARE_KEPT: \w+ = \d+;', 'const SPARE_KEPT: usize = 16;'
$t = $t -replace '(?m)^const STAGING_KEPT: \w+ = \d+;', 'const STAGING_KEPT: usize = 2;'
if ($t -eq $before) { Write-Warning 'pool.rs inchange : la declaration differe, verifie a la main.' }
else { Write-Utf8 $f $t; Write-Host '  SPARE_KEPT=16, STAGING_KEPT=2' }

Write-Host '== 2/6 residency.rs (seuils proportionnels) ==' -ForegroundColor Cyan
Write-Utf8 '.\crates\victory-gpu\src\residency.rs' @'
//! Host-memory admission for speculative texture work and reusable upload storage.
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use windows_sys::Win32::System::SystemInformation::{GlobalMemoryStatusEx, MEMORYSTATUSEX};

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;
static PRESSURED: AtomicBool = AtomicBool::new(false);
static HEADROOM: AtomicU64 = AtomicU64::new(u64::MAX);

fn memory_status() -> Option<MEMORYSTATUSEX> {
    // SAFETY: the API initializes the fields of a correctly sized structure.
    let mut status: MEMORYSTATUSEX = unsafe { std::mem::zeroed() };
    status.dwLength = std::mem::size_of::<MEMORYSTATUSEX>() as u32;
    (unsafe { GlobalMemoryStatusEx(&mut status) } != 0).then_some(status)
}

// The texture sweep may run for seconds inside a single submitted frame.
static NEXT_COMMIT_SAMPLE: AtomicU64 = AtomicU64::new(0);
static AVAILABLE_COMMIT: AtomicU64 = AtomicU64::new(u64::MAX);
static RETRY_UPLOAD_AT: AtomicU64 = AtomicU64::new(0);

pub(crate) fn allocation_error(error: &windows::core::Error) {
    if error.code() == windows::Win32::Foundation::E_OUTOFMEMORY {
        RETRY_UPLOAD_AT.fetch_max(crate::host::coarse_ms().saturating_add(500), Ordering::Relaxed);
    }
}

thread_local! {
    static STAGING_DEFERRED: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

pub(crate) fn note_staging_deferred() {
    STAGING_DEFERRED.set(true);
}

pub(crate) fn take_staging_deferred() -> bool {
    STAGING_DEFERRED.replace(false)
}

pub(crate) fn upload_refused() -> bool {
    crate::host::coarse_ms() < RETRY_UPLOAD_AT.load(Ordering::Relaxed)
}

fn sample_commit(now: u64) -> u64 {
    let next = NEXT_COMMIT_SAMPLE.load(Ordering::Relaxed);
    if now >= next
        && NEXT_COMMIT_SAMPLE
            .compare_exchange(next, now.saturating_add(32), Ordering::Relaxed, Ordering::Relaxed)
            .is_ok()
        && let Some(status) = memory_status()
    {
        AVAILABLE_COMMIT.store(status.ullAvailPageFile, Ordering::Relaxed);
    }
    AVAILABLE_COMMIT.load(Ordering::Relaxed)
}

fn has_upload_reserve(commit: u64, bake: bool) -> bool {
    // 16 GiB profile: refuse uploads early instead of at the 512 MiB floor.
    commit >= if bake { 384 * MIB } else { 1536 * MIB }
}

fn has_growth_reserve(commit: u64, bake: bool) -> bool {
    // A fresh 64 MiB speculative upload block costs too much here.
    commit >= if bake { 384 * MIB } else { 2048 * MIB }
}

/// Leave commit for game allocations and submissions already in flight while
/// still letting bindless textures and one-shot material bakes upload.
pub(crate) fn admit_texture_pass(bake: bool) -> bool {
    let now = crate::host::coarse_ms();
    if now < RETRY_UPLOAD_AT.load(Ordering::Relaxed) {
        return false;
    }
    has_upload_reserve(sample_commit(now), bake)
}

/// Whether the staging allocator may commit a brand-new OS upload buffer
/// (reusing existing free ranges in already-committed pool blocks stays open
/// whenever `admit_texture_pass` is true).
pub(crate) fn allow_staging_growth(bake: bool) -> bool {
    let now = crate::host::coarse_ms();
    if now < RETRY_UPLOAD_AT.load(Ordering::Relaxed) {
        return false;
    }
    has_growth_reserve(sample_commit(now), bake)
}

pub(crate) fn limited_host_ram() -> bool {
    static LIMITED: OnceLock<bool> = OnceLock::new();
    *LIMITED.get_or_init(|| memory_status().is_some_and(|s| s.ullTotalPhys <= 32 * GIB))
}

fn next_pressure(was: bool, physical: u64, commit: u64) -> bool {
    // Enter earlier, leave later: stay in economy mode on a 16 GiB host.
    if was {
        physical < 8 * GIB || commit < 10 * GIB
    } else {
        physical <= 6 * GIB || commit <= 8 * GIB
    }
}

/// Called by the once-per-second submission sweep. A failed sample keeps the last good state.
pub(crate) fn refresh() {
    let Some(status) = memory_status() else { return };
    let (physical, commit) = (status.ullAvailPhys, status.ullAvailPageFile);
    HEADROOM.store(physical.min(commit), Ordering::Relaxed);
    let was = pressured();
    let pressure = next_pressure(was, physical, commit);
    if pressure != was {
        PRESSURED.store(pressure, Ordering::Relaxed);
        if pressure {
            tracing::warn!(
                pid = std::process::id(),
                frame = crate::frame::current(),
                physical_free_mib = physical >> 20,
                available_commit_mib = commit >> 20,
                buffer_mirror_span_mib = crate::shadow::live_span_bytes() >> 20,
                texture_staging_mib = crate::texture::live_staging_bytes() >> 20,
                spare_scratch_mib = crate::host::ALIVE[4].load(Ordering::Relaxed) >> 20,
                game_filled_gpu_texture_mib = crate::resource::KINDS[1].load(Ordering::Relaxed) >> 20,
                "host memory pressure: limiting texture prefetch and idle upload storage"
            );
        } else {
            tracing::info!(physical_free_mib = physical >> 20, available_commit_mib = commit >> 20, "host memory pressure cleared");
        }
    }
}

pub(crate) fn headroom() -> Option<u64> {
    let bytes = HEADROOM.load(Ordering::Relaxed);
    (bytes != u64::MAX).then_some(bytes)
}

pub(crate) fn pressured() -> bool {
    PRESSURED.load(Ordering::Relaxed)
}

/// True when OS commit headroom is critically low (< 1.5 GiB) or an allocation
/// just failed with `E_OUTOFMEMORY`, requiring emergency throttling.
pub(crate) fn critical_commit() -> bool {
    let now = crate::host::coarse_ms();
    now < RETRY_UPLOAD_AT.load(Ordering::Relaxed) || sample_commit(now) < 1536 * MIB
}

/// A soft per-frame admission limit. A single texture can cross it. The
/// queue retains unserved slots so they can be retried on later frames.
pub(crate) fn prefetch_limit(bytes: u64, pressure: bool, critical: bool, limited: bool, staging: u64) -> u64 {
    if critical {
        bytes.min(8 << 20)
    } else if pressure || (limited && staging >= GIB / 2) {
        bytes.min(32 << 20)
    } else {
        bytes
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bake_and_lookahead_leave_room_for_live_game_allocations() {
        for (commit, bake, lookahead, growth) in [
            (128 * MIB, false, false, false),
            (384 * MIB, true, false, false),
            (1536 * MIB, true, true, false),
            (2048 * MIB, true, true, true),
        ] {
            assert_eq!(has_upload_reserve(commit, true), bake);
            assert_eq!(has_upload_reserve(commit, false), lookahead);
            assert_eq!(has_growth_reserve(commit, false), growth);
        }
    }

    #[test]
    fn either_constraint_enters_pressure_and_both_must_recover() {
        assert!(next_pressure(false, 12 * GIB, 4 * GIB));
        assert!(next_pressure(false, 3 * GIB, 16 * GIB));
        assert!(next_pressure(true, 4 * GIB, 7 * GIB));
        assert!(next_pressure(true, 6 * GIB, 5 * GIB));
        assert!(!next_pressure(true, 9 * GIB, 11 * GIB));
        assert!(!next_pressure(false, 7 * GIB, 9 * GIB));
    }

    #[test]
    fn prefetch_respects_existing_budgets_and_resumes_after_recovery() {
        assert_eq!(prefetch_limit(512 << 20, false, false, true, GIB / 2), 32 << 20);
        assert_eq!(prefetch_limit(512 << 20, false, false, true, GIB / 2 - 1), 512 << 20);
        assert_eq!(prefetch_limit(512 << 20, false, false, false, 2 * GIB), 512 << 20);
        assert_eq!(prefetch_limit(0, true, true, false, 0), 0);
        assert_eq!(prefetch_limit(8 << 20, true, true, false, 0), 8 << 20);
        assert_eq!(prefetch_limit(512 << 20, true, false, false, 0), 32 << 20);
        assert_eq!(prefetch_limit(512 << 20, true, true, false, 0), 8 << 20);
        assert_eq!(prefetch_limit(192 << 20, false, false, false, 0), 192 << 20);
    }
}
'@
Write-Host '  seuils 384M/1536M/2048M, tests mis a jour'

Write-Host '== 3/6 Cargo.toml (profil release) ==' -ForegroundColor Cyan
$c = [IO.File]::ReadAllText('.\Cargo.toml')
$c = $c -replace '(?s)\[profile\.release\]\r?\n(?:.*?\r?\n)*?(?=\[profile\.diag\])', @'
[profile.release]
debug = "line-tables-only"
lto = "thin"
codegen-units = 1
panic = "abort"
strip = "debuginfo"
incremental = false

'@
$c = $c -replace '(?s)(\[profile\.diag\]\r?\ninherits = "release"\r?\n)', "`$1panic = `"unwind`"`r`n"
Write-Utf8 '.\Cargo.toml' $c
Write-Host '  lto thin, codegen-units 1, panic abort, strip'

Write-Host '== 4/6 victory.toml ==' -ForegroundColor Cyan
Write-Utf8 '.\victory.toml' @"
[paths]
game_dir = '$GameDir'
cache_dir = 'D:\victory-data\cache'
data_dir = 'D:\victory-data\data'
test_titles = []
"@

Write-Host '== 5/6 scripts/play-16gb30.ps1 ==' -ForegroundColor Cyan
Write-Utf8 '.\scripts\play-16gb30.ps1' @'
# Profil 16 GiB / 30 FPS verrouille. Auto-suffisant : ne depend pas de play-foxhound.ps1.
#   .\scripts\play-16gb30.ps1 -Exe 'D:\Dump\game_scarlett_master.exe'
#   ... -Preload          compile les shaders et pipelines avant la partie
#   ... -Build diag       build diagnostique (plus lent, plus verbeux)
#   ... -Fps 24           autre cap (30 par defaut)
#   ... -NoHighPriority   ne pas passer le processus en priorite Haute
#   ... -AllowNoPageFile  continuer meme sans fichier d'echange
# Les preferences F1 sont ecartees : victory-settings.txt est deplace au demarrage.
param(
    [Parameter(Mandatory)][string]$Exe,
    [ValidateSet('release', 'diag')][string]$Build = 'release',
    [ValidateRange(10, 60)][int]$Fps = 30,
    [switch]$Preload,
    [switch]$NoHighPriority,
    [switch]$AllowNoPageFile
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent

$pf = Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue
if (-not $pf) {
    Write-Host 'Aucun fichier d''echange actif. Le commit atteint ~32 GiB : sans page file,'
    Write-Host 'le jeu tombera en OOM. sysdm.cpl > Avance > Performances > Memoire virtuelle.'
    if (-not $AllowNoPageFile) { $a = Read-Host 'Continuer quand meme ? (o/N)'; if ($a -notmatch '^[oOyY]') { return } }
} else {
    $pf | ForEach-Object { Write-Host ("Page file : {0} - {1} Mo alloues" -f $_.Name, $_.AllocatedBaseSize) }
}
$ram = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1)
Write-Host "RAM physique : $ram Go"
if (-not (Test-Path -LiteralPath $Exe)) { Write-Host "Introuvable : $Exe"; return }

$menuFile = Join-Path $repo 'victory-settings.txt'
if (Test-Path -LiteralPath $menuFile) {
    Move-Item -LiteralPath $menuFile -Destination (Join-Path $repo 'victory-settings.off.txt') -Force
    Write-Host 'victory-settings.txt ecarte (renomme victory-settings.off.txt).'
}

$victory = Join-Path $repo "target\$Build\victory.exe"
if (-not (Test-Path $victory)) {
    if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
        Write-Host "Pas de $victory et pas de cargo : installe Rust, puis relance."; return
    }
    Write-Host 'Compilation (plusieurs minutes la premiere fois)...'
    Push-Location $repo
    try {
        if ($Build -eq 'diag') { cargo build --locked --profile diag -p victory --features diagnostics }
        else { cargo build --release --locked -p victory }
    } finally { Pop-Location }
    if (-not (Test-Path $victory)) { Write-Host "La compilation n'a pas produit $victory."; return }
}

$d3d12Script = Join-Path $repo 'scripts\get-d3d12.ps1'
$d3d12Dir = Join-Path $repo "target\$Build\D3D12"
& $d3d12Script -To $d3d12Dir
if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { Write-Host "Echec du runtime D3D12 (code $LASTEXITCODE)."; return }
if (-not (Test-Path (Join-Path $d3d12Dir 'D3D12Core.dll'))) { Write-Host 'D3D12Core.dll absent.'; return }

$intervalUs = [int][math]::Round(1000000 / $Fps)
$settings = [ordered]@{
    VICTORY_FRAME_INTERVAL_US               = [string]$intervalUs
    VICTORY_PIPELINE_WORKERS                = '1'
    VICTORY_DSTORAGE_WORKERS                = '2'
    VICTORY_THIN                            = '0'
    VICTORY_JOIN_PARTS                      = '1'
    VICTORY_MAP_THREADS                     = '1'
    VICTORY_JOIN_COPIES                     = '1'
    VICTORY_LEVELS_ON_DEMAND                = '1'
    VICTORY_TEXTURE_NO_WAIT                 = '1'
    VICTORY_TEXTURE_STAGE_MS                = '8'
    VICTORY_TEXTURE_CATCHUP                 = '0'
    VICTORY_TEXTURE_ROOM_PERCENT            = '65'
    VICTORY_RIPE_BLOCKS                     = '2'
    VICTORY_POOL_SMALL                      = '0'
    VICTORY_QUEUE_HOST_TEXTURES             = '0'
    VICTORY_CARD_ROOM_FOR_TARGETS_MB        = '1536'
    VICTORY_CARD_ROOM_FOR_TARGETS_SETTLE_MS = '8000'
    VICTORY_CARD_ACCOUNTING                 = '1'
    VICTORY_SLOT_EVICT                      = '1'
    VICTORY_SLOT_EVICT_PERCENT              = '70'
    VICTORY_SLOT_EVICT_MB                   = '128'
    VICTORY_ALLOCATOR_TRIM                  = '1'
    VICTORY_BUDGET_PACK                     = '1'
    VICTORY_WC_NO_BACK                      = '1'
    VICTORY_WC_NO_BACK_MIN_KB               = '1024'
    VICTORY_SOFT_VIEWS                      = 'copies'
    VICTORY_HEAP_SYNC_FIRST                 = '1'
    VICTORY_SYNC_IN_PLACE                   = '1'
    VICTORY_SPANS_QUICK                     = '1'
    VICTORY_SYNC_FINE                       = '1'
    VICTORY_HEAP_SYNC_AT_SUBMIT             = '1'
    VICTORY_AMBIENT                         = '0.8'
    VICTORY_AMBIENT_AIR                     = '1.5'
    VICTORY_AMBIENT_SPECULAR                = '0'
    VICTORY_EARLY_DEPTH                     = '1'
    VICTORY_LEAVE_OUT                       = '02384a60fda6f2d0,731a39171b568298'
    VICTORY_PIPELINE_BOOK                   = '1'
    VICTORY_WINDOW_MAX                      = '1920x1080'
}
$keep = 'VICTORY_CONFIG', 'VICTORY_GAME_DIR', 'VICTORY_CACHE_DIR', 'VICTORY_DATA_DIR'
Get-ChildItem Env:VICTORY_* -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -notin $keep } | ForEach-Object { Remove-Item "Env:$($_.Name)" }
foreach ($k in $settings.Keys) { Set-Item "Env:$k" $settings[$k] }

Add-Type -Namespace W -Name T -MemberDefinition '[System.Runtime.InteropServices.DllImport("winmm.dll")] public static extern uint timeBeginPeriod(uint p); [System.Runtime.InteropServices.DllImport("winmm.dll")] public static extern uint timeEndPeriod(uint p);' -ErrorAction SilentlyContinue
try { [void][W.T]::timeBeginPeriod(1) } catch {}

$logs = Join-Path $env:LOCALAPPDATA 'victory\logs'
New-Item -ItemType Directory -Force $logs | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$log = Join-Path $logs "victory-16gb30-$stamp.log"
$logErr = Join-Path $logs "victory-16gb30-$stamp.err.log"
("# 16gb30 build=$Build fps=$Fps preload=$($Preload.IsPresent) switches: " +
    (($settings.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ' ')) |
    Set-Content -LiteralPath $log -Encoding UTF8
Write-Host "Journal : $log"

Push-Location $repo
try {
    if ($Preload) {
        Write-Host 'Precompilation des shaders et pipelines (long)...'
        & $victory preload ([IO.Path]::GetDirectoryName($Exe)) 2>&1 |
            ForEach-Object { $l = "# preload: $_"; Add-Content -LiteralPath $log -Value $l -Encoding UTF8; $l }
    }
    $argv = @('run', $Exe, '--console', 'series-s', '--execute')
    $p = Start-Process -FilePath $victory -ArgumentList $argv -WorkingDirectory $repo `
        -PassThru -NoNewWindow -RedirectStandardOutput $log -RedirectStandardError $logErr
    if (-not $NoHighPriority) { try { $p.PriorityClass = 'High' } catch {} }
    $p.WaitForExit()
    $code = $p.ExitCode
} finally {
    Pop-Location
    try { [void][W.T]::timeEndPeriod(1) } catch {}
}
if ((Test-Path $logErr) -and (Get-Item $logErr).Length -gt 0) {
    Add-Content -LiteralPath $log -Value '# --- stderr ---' -Encoding UTF8
    Get-Content -LiteralPath $logErr | Add-Content -LiteralPath $log -Encoding UTF8
}
Write-Host "Termine, code $code. Journal : $log"
exit $code
'@

Write-Host '== 6/6 Play-16GB-30FPS.cmd ==' -ForegroundColor Cyan
Write-Utf8 '.\Play-16GB-30FPS.cmd' @"
@echo off
setlocal EnableExtensions
rem Profil verrouille 16 GiB / 30 FPS : ignore les preferences F1, priorite Haute,
rem minuterie 1 ms, controle du fichier d'echange.

set "VICTORY_GAME_DIR=$GameDir"
if not exist "%VICTORY_GAME_DIR%\game_scarlett_master.exe" (
  echo Modifie VICTORY_GAME_DIR : game_scarlett_master.exe introuvable.
  echo Valeur actuelle : "%VICTORY_GAME_DIR%"
  pause
  exit /b 2
)

set "exe=%VICTORY_GAME_DIR%\game_scarlett_master.exe"
set "script=%~dp0scripts\play-16gb30.ps1"
if not exist "%script%" (
  echo Lanceur manquant : "%script%"
  pause
  exit /b 2
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%script%" -Exe "%exe%" -Build release -Preload
set "result=%errorlevel%"
echo.
if not "%result%"=="0" echo Sortie avec le code %result%.
pause
exit /b %result%
"@

Write-Host ''
Write-Host '== Resume ==' -ForegroundColor Green
git status --short
Write-Host ''
Write-Host 'Verifie: git diff -- crates/victory-gpu/src/pool.rs'
if ($Build) {
    Write-Host '== Compilation ==' -ForegroundColor Cyan
    cargo build --release -p victory
    if ($LASTEXITCODE -ne 0) { throw "cargo build a echoue ($LASTEXITCODE)" }
    cargo test -p victory-gpu residency
    if ($LASTEXITCODE -ne 0) { throw "tests en echec ($LASTEXITCODE)" }
}