# DS exocad sync — nolasa implantu detaļas no exocad projektiem un nosūta uz dspasutijums (Supabase).
# Lasa tikai *.constructionInfo un *.modelInfo. Neko nemaina exocad mapēs.
$ErrorActionPreference = 'Stop'

$CadData = 'C:\exocad-DentalCAD3.3-SR1-2026-01-16\CAD-Data'
$Url     = 'https://vlpvndwbqemlyahckafa.supabase.co/rest/v1/rpc/exocad_ingest'
$Key     = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InZscHZuZHdicWVtbHlhaGNrYWZhIiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODIzODUyMTEsImV4cCI6MjA5Nzk2MTIxMX0.R2VntiHYhen-MGDmhvyZfEoV3kRH-_K7aTZsFmsaUjM'
$Secret  = '41a670a8fb0d233612d06912584aa5a63227db334204a8c0'
$FirstRunDays = 120

$Dir   = Split-Path -Parent $MyInvocation.MyCommand.Path
$State = Join-Path $Dir 'state.txt'
$Log   = Join-Path $Dir 'sync.log'

function Write-Log($msg) {
  $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  ' + $msg
  Add-Content -LiteralPath $Log -Value $line -Encoding UTF8
}

# Viena kopija vienlaikus
$mutex = New-Object System.Threading.Mutex($false, 'Global\DS-exocad-sync')
if (-not $mutex.WaitOne(0)) { exit 0 }

try {
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  $inv = [Globalization.CultureInfo]::InvariantCulture

  if (Test-Path -LiteralPath $State) {
    $since = [datetime]::Parse((Get-Content -LiteralPath $State -Raw).Trim(), $inv, [Globalization.DateTimeStyles]::RoundtripKind)
  } else {
    $since = (Get-Date).AddDays(-$FirstRunDays)
  }
  $since = $since.AddMinutes(-10)
  $runStart = Get-Date

  $sent = 0; $errors = 0
  foreach ($proj in Get-ChildItem -LiteralPath $CadData -Directory -ErrorAction SilentlyContinue) {
    $ci = Get-ChildItem -LiteralPath $proj.FullName -Filter '*.constructionInfo' -File -ErrorAction SilentlyContinue |
          Where-Object { $_.Name -notlike '*autosave*' } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $ci) { continue }
    $mi = Get-ChildItem -LiteralPath $proj.FullName -Filter '*.modelInfo' -File -ErrorAction SilentlyContinue |
          Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $changed = ($ci.LastWriteTime -gt $since) -or ($mi -and $mi.LastWriteTime -gt $since)
    if (-not $changed) { continue }

    try {
      # Analogi no modeļa faila: zobs -> analoga modelis
      $analog = @{}
      if ($mi) {
        $mx = New-Object System.Xml.XmlDocument
        $mx.Load($mi.FullName)
        foreach ($n in $mx.SelectNodes('//*[ModelLabAnalogRetentionMesh and Number]')) {
          $num = $n.SelectSingleNode('Number').InnerText.Trim()
          $mesh = $n.SelectSingleNode('ModelLabAnalogRetentionMesh').InnerText.Trim()
          if ($num -and $mesh) { $analog[$num] = $mesh }
        }
      }

      $x = New-Object System.Xml.XmlDocument
      $x.Load($ci.FullName)
      $teeth = New-Object System.Collections.ArrayList
      foreach ($t in $x.SelectNodes('//Tooth')) {
        $descNode = $t.SelectSingleNode('ImplantLibraryEntryDescriptor')
        if (-not $descNode -or -not $descNode.InnerText.Trim()) { continue }
        $num = $t.SelectSingleNode('Number').InnerText.Trim()
        $disp = $t.SelectSingleNode('ImplantLibraryEntryDisplayInformation')
        $rec = $t.SelectSingleNode('ReconstructionType')
        [void]$teeth.Add([ordered]@{
          tooth   = $num
          desc    = $descNode.InnerText.Trim()
          display = $(if ($disp) { $disp.InnerText.Trim() } else { $null })
          recon   = $(if ($rec) { $rec.InnerText.Trim() } else { $null })
          analog  = $(if ($analog.ContainsKey($num)) { $analog[$num] } else { $null })
        })
      }
      if ($teeth.Count -eq 0) { continue }

      $mtime = $ci.LastWriteTimeUtc
      if ($mi -and $mi.LastWriteTimeUtc -gt $mtime) { $mtime = $mi.LastWriteTimeUtc }
      $project = [ordered]@{
        folder = $proj.Name
        pc     = $env:COMPUTERNAME
        mtime  = $mtime.ToString('yyyy-MM-ddTHH:mm:ssZ', $inv)
        teeth  = $teeth
      }
      $body = @{ p_secret = $Secret; p_project = $project } | ConvertTo-Json -Depth 8 -Compress
      $headers = @{ apikey = $Key; Authorization = "Bearer $Key" }
      Invoke-RestMethod -Method Post -Uri $Url -Headers $headers -ContentType 'application/json; charset=utf-8' `
        -Body ([Text.Encoding]::UTF8.GetBytes($body)) | Out-Null
      $sent++
      Write-Log ("OK   " + $proj.Name + " (" + $teeth.Count + " impl.)")
    } catch {
      $errors++
      Write-Log ("KĻŪDA " + $proj.Name + ": " + $_.Exception.Message)
    }
  }

  if ($errors -eq 0) {
    Set-Content -LiteralPath $State -Value $runStart.ToString('o', $inv) -Encoding ASCII
  }
  if ($sent -gt 0 -or $errors -gt 0) { Write-Log ("Gatavs: nosūtīti $sent, kļūdas $errors") }

  # Žurnālu tur īsu
  if ((Test-Path -LiteralPath $Log) -and (Get-Item -LiteralPath $Log).Length -gt 200KB) {
    Get-Content -LiteralPath $Log -Tail 500 | Set-Content -LiteralPath $Log -Encoding UTF8
  }
} catch {
  Write-Log ("KĻŪDA: " + $_.Exception.Message)
} finally {
  $mutex.ReleaseMutex()
}
