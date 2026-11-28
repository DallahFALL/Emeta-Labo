<#
.SYNOPSIS
    Purge complète pré-production des données de test CORTEX (NocoDB v3 + PostgreSQL).
.EXAMPLE
    $env:NOCODB_TOKEN = "VOTRE_TOKEN_NOCODB"
    .\purge-cortex-tests.ps1 -PurgeAllMissions -DeleteTestExperts
    .\purge-cortex-tests.ps1 -Execute -PurgeAllMissions -DeleteTestExperts
#>

[CmdletBinding()]
param(
    [string]$NocoDbBaseUrl    = "https://base.e-metalabs.com/api/v3/data/pch2k3ljr1ut4if",
    [string]$DispatchTableId  = "mx7qf4wk9q12dyu",
    [string]$MissionsTableId  = "mv1cb6xm00g6rf5",
    [string]$ExpertsTableId   = "mphgy69rmbhb7es",
    [string]$LogsTableId      = "mus18e5bqest9h3",
    [string]$NocoDbToken      = $env:NOCODB_TOKEN,

    [string]$TestMarker       = "AUDIT-TEST-2026",
    [string[]]$MissionRefs    = @(),
    [switch]$PurgeAllMissions,
    [switch]$DeleteTestExperts,

    [switch]$Execute,
    [string]$SqlOutputPath    = ".\purge-cortex-generated.sql",
    [string]$SshTarget        = "",
    [string]$PgUser           = "postgres",
    [string]$PgDatabase       = "postgres"
)

$ErrorActionPreference = "Stop"

function Invoke-NocoDb {
    param(
        [string]$Method,
        [string]$Uri,
        [array]$BodyItems = $null,
        [int]$BatchSize = 20
    )
    $headers = @{
        "xc-token" = $NocoDbToken
        "Accept"   = "application/json"
    }
    if ($null -eq $BodyItems -or $BodyItems.Count -eq 0) {
        return Invoke-RestMethod -Method $Method -Uri $Uri -Headers $headers
    }
    $results = @()
    for ($i = 0; $i -lt $BodyItems.Count; $i += $BatchSize) {
        $end = [Math]::Min($i + $BatchSize - 1, $BodyItems.Count - 1)
        $chunk = @($BodyItems[$i..$end])
        $jsonPayload = if ($chunk.Count -eq 1) {
            "[" + ($chunk[0] | ConvertTo-Json -Depth 10 -Compress) + "]"
        } else {
            ConvertTo-Json -InputObject @($chunk) -Depth 10 -Compress
        }
        $results += Invoke-RestMethod -Method $Method -Uri $Uri -Headers $headers `
            -ContentType "application/json; charset=utf-8" `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($jsonPayload))
    }
    return $results
}

function Get-AllRecords([string]$TableId) {
    $all = @()
    $page = 1
    do {
        $resp = Invoke-NocoDb -Method "GET" -Uri "$NocoDbBaseUrl/$TableId/records?page=$page&pageSize=100"
        $batch = if ($resp.records) { @($resp.records) } elseif ($resp.list) { @($resp.list) } else { @() }
        $all += $batch
        $hasMore = ($batch.Count -eq 100) -and ($resp.next -or $resp.pageInfo.isLastPage -eq $false)
        $page++
    } while ($hasMore -and $page -le 20)
    return $all
}

Write-Host "==================================================================" -ForegroundColor Cyan
Write-Host "   e-META LABS | PURGE PRÉ-PRODUCTION CORTEX (NOCODB v3 + PGSQL)  " -ForegroundColor Cyan
Write-Host "==================================================================" -ForegroundColor Cyan
if (-not $Execute) {
    Write-Host "[MODE SIMULATION] Aucune donnée modifiée (ajoutez -Execute pour valider)." -ForegroundColor Yellow
} else {
    Write-Host "[MODE EXÉCUTION] Suppression définitive activée !" -ForegroundColor Red
}

if ([string]::IsNullOrWhiteSpace($NocoDbToken)) {
    $sec = Read-Host "Jeton API NocoDB (xc-token)" -AsSecureString
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try { $NocoDbToken = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr) }
    finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}
if ([string]::IsNullOrWhiteSpace($NocoDbToken)) { throw "Jeton NocoDB requis." }

# [1/5] Registre_Missions
Write-Host "`n[1/5] Lecture de Registre_Missions ($MissionsTableId)..." -ForegroundColor White
$allMissions = Get-AllRecords $MissionsTableId
$targetMissions = @()
foreach ($row in $allMissions) {
    $f = if ($row.fields) { $row.fields } else { $row }
    $id = if ($row.id) { [int]$row.id } else { [int]$f.Id }
    $ref = [string]$f.Mission_Ref
    $title = [string]$f.Title
    $ctx = [string]$f.Contexte_Extrait

    $hit = $PurgeAllMissions.IsPresent -or
           ($MissionRefs -contains $ref) -or
           ($title -match 'Test E2E') -or
           (-not [string]::IsNullOrWhiteSpace($TestMarker) -and $ctx -like "*$TestMarker*")
    if ($hit -and $id -gt 0) {
        $targetMissions += [PSCustomObject]@{ Id = $id; MissionRef = $ref; Title = $title; Statut = [string]$f.Statut_Mandat }
    }
}
Write-Host "  -> $($targetMissions.Count) mission(s) ciblée(s) :" -ForegroundColor Yellow
$targetMissions | Format-Table -AutoSize

# [2/5] Dispatch_Cascade
Write-Host "[2/5] Lecture de Dispatch_Cascade ($DispatchTableId)..." -ForegroundColor White
$allDispatch = Get-AllRecords $DispatchTableId
$targetRefs = @($targetMissions | ForEach-Object { $_.MissionRef } | Where-Object { $_ })
$targetDispatch = @()
foreach ($row in $allDispatch) {
    $f = if ($row.fields) { $row.fields } else { $row }
    $id = if ($row.id) { [int]$row.id } else { [int]$f.Id }
    $rawJson = ($row | ConvertTo-Json -Depth 5 -Compress)
    $hit = $PurgeAllMissions.IsPresent -or ([string]::IsNullOrWhiteSpace($f.Title))
    if (-not $hit) {
        foreach ($r in $targetRefs) { if ($rawJson -like "*$r*") { $hit = $true; break } }
    }
    if ($hit -and $id -gt 0) { $targetDispatch += @{ id = $id } }
}
Write-Host "  -> $($targetDispatch.Count) ligne(s) ciblée(s) dans Dispatch_Cascade."

# [3/5] Référentiel des Consultants Accrédités
Write-Host "[3/5] Lecture de Référentiel des Consultants Accrédités ($ExpertsTableId)..." -ForegroundColor White
$allExperts = Get-AllRecords $ExpertsTableId
$testExperts = @()
foreach ($row in $allExperts) {
    $f = if ($row.fields) { $row.fields } else { $row }
    $id = if ($row.id) { [int]$row.id } else { [int]$f.Id }
    $nom = [string]($f.Nom_Complet + " " + $f.Title)
    $expCode = [string]$f.Expert_ID
    if ($id -gt 0 -and ($nom -match 'Test E2E' -or $expCode -eq 'EXP-Mam-5')) {
        $testExperts += [PSCustomObject]@{ Id = $id; ExpertID = $expCode; Nom = [string]$f.Nom_Complet; Statut = [string]$f.Statut_Disponibilite }
    }
}
Write-Host "  -> $($testExperts.Count) profil(s) expert(s) de test détecté(s) :" -ForegroundColor Yellow
$testExperts | Format-Table -AutoSize

# [4/5] Logs_Communications
Write-Host "[4/5] Lecture de Logs_Communications ($LogsTableId)..." -ForegroundColor White
$allLogs = Get-AllRecords $LogsTableId
$targetLogs = @()
foreach ($row in $allLogs) {
    $f = if ($row.fields) { $row.fields } else { $row }
    $id = if ($row.id) { [int]$row.id } else { [int]$f.Id }
    $rawJson = ($row | ConvertTo-Json -Depth 5 -Compress)
    $hit = $PurgeAllMissions.IsPresent
    if (-not $hit) {
        foreach ($r in $targetRefs) { if ($rawJson -like "*$r*") { $hit = $true; break } }
    }
    if ($hit -and $id -gt 0) { $targetLogs += @{ id = $id } }
}
Write-Host "  -> $($targetLogs.Count) log(s) ciblé(s) dans Logs_Communications."

if ($Execute) {
    $confirm = Read-Host "`nConfirmez-vous la purge définitive NocoDB ? Tapez 'PURGER'"
    if ($confirm -ne "PURGER") { Write-Host "Annulé." -ForegroundColor Yellow; exit 0 }

    if ($targetDispatch.Count -gt 0) {
        Invoke-NocoDb -Method "DELETE" -Uri "$NocoDbBaseUrl/$DispatchTableId/records" -BodyItems $targetDispatch | Out-Null
        Write-Host "  [OK] $($targetDispatch.Count) ligne(s) supprimée(s) de Dispatch_Cascade." -ForegroundColor Green
    }
    if ($targetMissions.Count -gt 0) {
        $delMis = @($targetMissions | ForEach-Object { @{ id = $_.Id } })
        Invoke-NocoDb -Method "DELETE" -Uri "$NocoDbBaseUrl/$MissionsTableId/records" -BodyItems $delMis | Out-Null
        Write-Host "  [OK] $($targetMissions.Count) mission(s) supprimée(s) de Registre_Missions." -ForegroundColor Green
    }
    if ($testExperts.Count -gt 0) {
        if ($DeleteTestExperts) {
            $delExp = @($testExperts | ForEach-Object { @{ id = $_.Id } })
            Invoke-NocoDb -Method "DELETE" -Uri "$NocoDbBaseUrl/$ExpertsTableId/records" -BodyItems $delExp | Out-Null
            Write-Host "  [OK] $($testExperts.Count) expert(s) de test supprimé(s)." -ForegroundColor Green
        } else {
            $patchExp = @($testExperts | ForEach-Object { @{ id = $_.Id; fields = @{ Statut_Disponibilite = "Indisponible" } } })
            Invoke-NocoDb -Method "PATCH" -Uri "$NocoDbBaseUrl/$ExpertsTableId/records" -BodyItems $patchExp | Out-Null
            Write-Host "  [OK] $($testExperts.Count) expert(s) de test basculé(s) sur Indisponible." -ForegroundColor Green
        }
    }
    if ($targetLogs.Count -gt 0) {
        Invoke-NocoDb -Method "DELETE" -Uri "$NocoDbBaseUrl/$LogsTableId/records" -BodyItems $targetLogs | Out-Null
        Write-Host "  [OK] $($targetLogs.Count) log(s) supprimé(s) de Logs_Communications." -ForegroundColor Green
    }
}

# [5/5] Script SQL PostgreSQL
Write-Host "`n[5/5] Génération du script SQL PostgreSQL ($SqlOutputPath)..." -ForegroundColor White
$sql = @("-- Purge PostgreSQL $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')", "BEGIN;")
if ($PurgeAllMissions) {
    $sql += "TRUNCATE TABLE cortex_mission_claims;"
} elseif ($targetRefs.Count -gt 0) {
    $inList = ($targetRefs | Sort-Object -Unique | ForEach-Object { "'$_'" }) -join ", "
    $sql += "DELETE FROM cortex_mission_claims WHERE mission_ref IN ($inList);"
}
$sql += "SELECT COUNT(*) AS verrous_restants FROM cortex_mission_claims;"
$sql += "COMMIT;"
$sqlText = $sql -join "`n"
[System.IO.File]::WriteAllText($SqlOutputPath, $sqlText, [System.Text.UTF8Encoding]::new($false))
Write-Host "  [OK] Script SQL généré : $SqlOutputPath" -ForegroundColor Green

if ($Execute -and -not [string]::IsNullOrWhiteSpace($SshTarget)) {
    $sqlText | ssh $SshTarget "PG_C=\$(docker ps --format '{{.Names}}' | grep -E 'postgres|pgsql' | head -n1); docker exec -i \$PG_C psql -v ON_ERROR_STOP=1 -U $PgUser -d $PgDatabase"
    Write-Host "  [OK] Table cortex_mission_claims purgée sur le VPS." -ForegroundColor Green
}