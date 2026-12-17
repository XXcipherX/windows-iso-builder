# Internal worker for .github/workflows/build.yml.
param(
  [Parameter(Mandatory)]
  [ValidateNotNullOrEmpty()]
  [string]$windowsTargetName,

  [Parameter(Mandatory)]
  [ValidateNotNullOrEmpty()]
  [string]$destinationDirectory,

  [Parameter(Mandatory)]
  [ValidateSet("x64", "arm64")]
  [string]$architecture,

  [Parameter(Mandatory)]
  [ValidateSet("pro", "home")]
  [string]$edition,

  [Parameter(Mandatory)]
  [ValidateSet("nb-no", "fr-ca", "fi-fi", "lv-lv", "es-es", "en-gb", "zh-tw", "th-th", "sv-se", "en-us", "es-mx", "bg-bg", "hr-hr", "pt-br", "el-gr", "cs-cz", "it-it", "sk-sk", "pl-pl", "sl-si", "neutral", "ja-jp", "et-ee", "ro-ro", "fr-fr", "pt-pt", "ar-sa", "lt-lt", "hu-hu", "da-dk", "zh-cn", "uk-ua", "tr-tr", "ru-ru", "nl-nl", "he-il", "ko-kr", "sr-latn-rs", "de-de")]
  [string]$lang,
  [switch]$esd,
  [switch]$netfx3,
  [string]$revision,
  [switch]$PrepareMediaOnly
)

Set-StrictMode -Version Latest
$ProgressPreference = 'SilentlyContinue'
$ErrorActionPreference = 'Stop'

$preview  = $false

trap {
  Write-Host "ERROR: $_"
  @(($_.ScriptStackTrace -split '\r?\n') -replace '^(.*)$','ERROR: $1') | Write-Host
  @(($_.Exception.ToString() -split '\r?\n') -replace '^(.*)$','ERROR EXCEPTION: $1') | Write-Host
  Exit 1
}

# ------------------------------
# Log helpers + converter bucketed progress (no aria2 parsing)
# ------------------------------
$script:reAnsi = [regex]'\x1B\[[0-9;]*[A-Za-z]'
$script:LastPrintedLine = $null
$script:ConverterVersion = $null
function Write-CleanLine([string]$text) {
  $clean = $script:reAnsi.Replace(($text ?? ''), '')
  if ($clean -eq $script:LastPrintedLine) { return }
  $script:LastPrintedLine = $clean
  Write-Host $clean
}

# Progress buckets (0/10/.../100), scoped to one operation and progress cycle.
$script:DismLastBucket = -1
$script:ProgressSource = 'UUP'
$script:ProgressCycle = 1
$script:DismEveryPercent = if ($env:DISM_PROGRESS_STEP) { [int]$env:DISM_PROGRESS_STEP } else { 10 }
$script:DismNormalizeOutput = if ($env:DISM_PROGRESS_RAW -eq '1') { $false } else { $true }

$script:reArchiving = [regex]'Archiving file data:\s+.*?\((\d+)%\)\s+done'
$script:reBracket   = [regex]'\[\s*[= \-]*\s*(\d+(?:[.,]\d+)?)%\s*[= \-]*\s*\]'
$script:reLoosePct  = [regex]'(^|\s)(\d{1,3})(?:[.,]\d+)?%(\s|$)'

function Get-ProgressFromText([string]$text) {
  if ([string]::IsNullOrEmpty($text)) { return $null }
  $t = $script:reAnsi.Replace($text, '')
  $source = $null

  $m = $script:reArchiving.Match($t)
  if ($m.Success) {
    $source = 'wimlib'
    $pct = [int]$m.Groups[1].Value
  } else {
    $m = $script:reBracket.Match($t)
    if ($m.Success) {
      $value = $m.Groups[1].Value -replace ',', '.'
      $pct = [int][math]::Floor([double]::Parse($value, [System.Globalization.CultureInfo]::InvariantCulture))
    } else {
      $m = $script:reLoosePct.Match($t)
      if (-not $m.Success) { return $null }
      $pct = [int]$m.Groups[2].Value
    }
  }

  if ($pct -lt 0 -or $pct -gt 100) { return $null }
  return @{
    Percent = $pct
    Source = $source
    # Keep success messages, warnings and errors that share a progress line.
    Message = $t.Remove($m.Index, $m.Length).Trim()
  }
}

function Reset-ProgressSession([string]$source = 'UUP') {
  $script:DismLastBucket = -1
  $script:ProgressSource = $source
  $script:ProgressCycle = 1
}

function Update-ProgressContext([string]$line) {
  $clean = $script:reAnsi.Replace($line, '')
  if ($clean -match '^\s*(Deployment Image Servicing and Management tool|Processing\s+\d+\s+of\s+\d+\s+-|Mounting image|Saving image|Applying image|Exporting image|Unmounting image)') {
    Reset-ProgressSession 'DISM'
  } elseif ($clean -match '^\s*Using\s+\S+\s+compression\b') {
    Reset-ProgressSession 'wimlib'
  } elseif ($clean -match '^\s*(=== |The operation completed successfully\.)') {
    if ($clean -match '^\s*===\s+Running UUP Converter\s+(v[0-9][a-z0-9._-]{0,31})\s+===\s*$') {
      $script:ConverterVersion = $Matches[1]
    }
    Reset-ProgressSession
  }
}

function Emit-ProgressBucket([int]$pct) {
  $bucket = [int]([math]::Floor($pct / $script:DismEveryPercent) * $script:DismEveryPercent)
  if ($bucket -le $script:DismLastBucket) { return $false }
  $script:DismLastBucket = $bucket

  # A cycle reaching 100% does not mean the command has completed successfully.
  $prefix = if ($script:DismNormalizeOutput) { "[$($script:ProgressSource)] " } else { '' }
  Write-CleanLine ("{0}Progress (cycle {1}): {2}%" -f $prefix, $script:ProgressCycle, $bucket)

  return $true
}

function Process-ProgressLine([string]$line) {
  $progress = Get-ProgressFromText $line
  if ($null -eq $progress) { return $false }
  if ($progress.Source -and $progress.Source -ne $script:ProgressSource) {
    Reset-ProgressSession $progress.Source
  }
  # Make a new local scale explicit instead of silently going backwards.
  if ($script:DismLastBucket -ge 0 -and $progress.Percent -lt $script:DismLastBucket) {
    $script:ProgressCycle++
    $script:DismLastBucket = -1
  }
  [void](Emit-ProgressBucket $progress.Percent)
  if ($progress.Message) {
    Write-CleanLine $progress.Message
    if ($progress.Message -match '^The operation completed successfully\.') {
      Reset-ProgressSession
    }
  }
  return $true
}

# ------------------------------
# Basic metadata helpers
# ------------------------------
$arch = if ($architecture -eq "x64") { "amd64" } else { "arm64" }

function Get-EditionName($e) {
  switch ($e.ToLower()) {
    "home"  { "Core" }
    default { "Professional" }
  }
}

# Match Schneegans UnattendGenerator.Serialize: keep the UTF-8 declaration, but write ASCII without a BOM.
function Write-UnattendDocument([System.Xml.XmlDocument]$Document, [string]$OutputPath) {
  $stream = [System.IO.MemoryStream]::new()
  try {
    $headerWriter = [System.IO.StreamWriter]::new($stream, [System.Text.Encoding]::ASCII, 1024, $true)
    try {
      $headerWriter.Write('<?xml version="1.0" encoding="utf-8"?>' + "`r`n")
    } finally {
      $headerWriter.Dispose()
    }

    $writerSettings = [System.Xml.XmlWriterSettings]::new()
    $writerSettings.Encoding = [System.Text.Encoding]::ASCII
    $writerSettings.OmitXmlDeclaration = $true
    $writerSettings.CloseOutput = $true
    $writerSettings.Indent = $true
    $writerSettings.IndentChars = "`t"
    $writerSettings.NewLineChars = "`r`n"
    $writer = [System.Xml.XmlWriter]::Create($stream, $writerSettings)
    try { $Document.Save($writer) } finally { $writer.Dispose() }

    [System.IO.File]::WriteAllBytes($OutputPath, $stream.ToArray())
  } finally {
    $stream.Dispose()
  }
}

function New-BuildAnswerFile([string]$OutputPath) {
  $document = [System.Xml.XmlDocument]::new()
  $document.PreserveWhitespace = $true
  $document.Load((Join-Path $PSScriptRoot 'autounattend.xml'))

  $components = @($document.SelectNodes("//*[local-name()='component']"))
  if ($components.Count -eq 0) { throw 'No component nodes found in autounattend.xml.' }
  $components | ForEach-Object { $_.SetAttribute('processorArchitecture', $arch) }

  $keyNode = $document.SelectSingleNode("//*[local-name()='ProductKey']/*[local-name()='Key']")
  if (-not $keyNode) { throw 'Windows Setup product key not found in autounattend.xml.' }
  $productKeys = @{
    pro  = 'VK7JG-NPHTM-C97JM-9MPGT-3V66T'
    home = 'YTMG3-N6DKC-DKB77-7M9GH-8HVX7'
  }
  $keyNode.InnerText = $productKeys[$edition.ToLowerInvariant()]

  Write-UnattendDocument -Document $document -OutputPath $OutputPath
}

$TARGETS = @{
  "win11-26h2"              = @{ baseBuild="26300"; edition=(Get-EditionName $edition); allowedRings=@("Retail","RP","ReleasePreview") }
  "win11-26h2-beta"         = @{ baseBuild="26320"; edition=(Get-EditionName $edition); preview=$true; allowedRings=@("Wis","Beta"); targetRelease="26200"; displayVersion="26H2 BETA" }
  "win11-26h2-experimental" = @{ baseBuild="26340"; edition=(Get-EditionName $edition); preview=$true; allowedRings=@("Wif","Dev"); targetRelease="26200"; displayVersion="26H2 EXPERIMENTAL" }
  "win11-26h1"              = @{ baseBuild="28000"; edition=(Get-EditionName $edition); allowedRings=@("Retail","RP","ReleasePreview") }
  "win11-26h1-beta"         = @{ baseBuild="28020"; edition=(Get-EditionName $edition); preview=$true; allowedRings=@("Wis","Beta"); targetRelease="28000"; displayVersion="26H1 BETA" }
  "win11-26h1-experimental" = @{ baseBuild="28120"; edition=(Get-EditionName $edition); preview=$true; allowedRings=@("Wif","Dev"); targetRelease="28000"; displayVersion="26H1 EXPERIMENTAL" }
  "win11-25h2"              = @{ baseBuild="26200"; edition=(Get-EditionName $edition); allowedRings=@("Retail","RP","ReleasePreview") }
  "win11-25h2-beta"         = @{ baseBuild="26220"; edition=(Get-EditionName $edition); preview=$true; allowedRings=@("Wis","Beta"); targetRelease="26200"; displayVersion="25H2 BETA" }
  "win11-future-platforms"  = @{ edition=(Get-EditionName $edition); preview=$true; allowedRings=@("Wif","Dev","Canary"); targetRelease="-1"; displayVersion="FUTURE PLATFORMS" }
}

if (-not $TARGETS.ContainsKey($windowsTargetName)) {
  throw "Unsupported Windows target '$windowsTargetName'. Valid targets: $(@($TARGETS.Keys | Sort-Object) -join ', ')"
}

function Resolve-RequestedBuild([string]$targetName, [hashtable]$target, [string]$revision) {
  if ([string]::IsNullOrWhiteSpace($revision)) { return $null }

  $requested = $revision.Trim()
  if ($requested -match '^[0-9]+\.[0-9]+$') {
    if ($target.ContainsKey('baseBuild') -and $requested -notlike "$($target.baseBuild).*") {
      throw "Build '$requested' does not match target '$targetName'. Expected $($target.baseBuild).*."
    }
    return $requested
  }
  if ($requested -match '^[0-9]+$') {
    if (-not $target.ContainsKey('baseBuild')) {
      throw "Target '$targetName' requires a full build number such as 29599.1000."
    }
    return "$($target.baseBuild).$requested"
  }
  throw "Invalid revision '$revision'. Use a full build number such as 26340.9233, or a numeric suffix for a fixed branch."
}

$currentTarget = $TARGETS[$windowsTargetName]
$currentTarget.requestedBuild = Resolve-RequestedBuild $windowsTargetName $currentTarget $revision
$buildSearch = $currentTarget.requestedBuild ?? $currentTarget['baseBuild']
$currentTarget.search = if ($buildSearch) { "windows 11 $buildSearch $arch" } else { "windows 11 $arch" }
if ($currentTarget.ContainsKey('preview') -and $currentTarget.preview) {
  $preview = $true
}

function New-QueryString([hashtable]$parameters) {
  @($parameters.GetEnumerator() | ForEach-Object { "$($_.Key)=$([System.Net.WebUtility]::UrlEncode([string]$_.Value))" }) -join '&'
}

function Get-ApiItemNames($value) {
  if ($null -eq $value) { return @() }

  if ($value -is [System.Collections.IDictionary]) {
    return @($value.Keys | ForEach-Object { [string]$_ })
  }

  if ($value -is [System.Collections.IEnumerable] -and -not ($value -is [string])) {
    return @($value | ForEach-Object {
      if ($null -ne $_) { [string]$_ }
    })
  }

  return @($value.PSObject.Properties | ForEach-Object { $_.Name })
}

function Invoke-UupDumpApi([string]$name, [hashtable]$body) {
  for ($n = 0; $n -lt 15; ++$n) {
    if ($n) {
      Write-CleanLine "Waiting a bit before retrying the uup-dump api ${name} request #$n"
      Start-Sleep -Seconds 10
      Write-CleanLine "Retrying the uup-dump api ${name} request #$n"
    }
    try {
      $qs = if ($body) { '?' + (New-QueryString $body) } else { '' }
      return Invoke-RestMethod -Method Get -Uri ("https://api.uupdump.net/{0}.php{1}" -f $name, $qs)
    } catch {
      # listid returns HTTP 400 for an empty search. Retrying cannot fix the revision.
      if ($name -eq 'listid' -and $_.ErrorDetails -and $_.ErrorDetails.Message -match '"error"\s*:\s*"SEARCH_NO_RESULTS"') {
        return @{ response = @{ builds = @() } }
      }
      Write-CleanLine "WARN: failed the uup-dump api $name request: $_"
    }
  }
  throw "timeout making the uup-dump api $name request"
}

function Get-UupDumpIso($name, $target) {
  Write-CleanLine "Getting the $name metadata"
  $result = Invoke-UupDumpApi listid @{ search = $target.search }

  # PHP serializes consecutive keys starting at zero as a JSON array.
  $builds = $result.response.builds
  $candidateBuilds = @(
    if ($builds -is [array]) {
      $builds
    } else {
      $builds.PSObject.Properties | ForEach-Object { $_.Value }
    }
  )
  if ($candidateBuilds.Count -eq 0) {
    Write-CleanLine "No UUP candidates were returned for search '$($target.search)'."
    return $null
  }

  if (-not $target.requestedBuild) {
    Write-CleanLine "Revision not specified; selecting the latest matching UUP candidate from API order."
  }
  else {
    Write-CleanLine "Requiring exact UUP build $($target.requestedBuild)."
  }

  foreach ($candidate in $candidateBuilds) {
    $id = $candidate.uuid
    # listid searches substrings across the title, build and architecture.
    $build = [string]$candidate.build
    if ($candidate.arch -ne $arch -or $build -notmatch '^[0-9]+\.[0-9]+$') { continue }
    if ($target.requestedBuild -and $build -ne $target.requestedBuild) {
      Write-CleanLine "Skipping candidate ${id}: requested $($target.requestedBuild), got $build."
      continue
    }
    if ($target.ContainsKey('baseBuild') -and $build -notlike "$($target.baseBuild).*") { continue }
    if ($candidate.title -match '\.NET Framework|\bQuality Update\b') {
      Write-CleanLine "Skipping candidate ${id}: standalone update ($($candidate.title))."
      continue
    }

    $uupDumpUrl = 'https://uupdump.net/selectlang.php?' + (New-QueryString @{ id = $id })
    Write-CleanLine "Checking $name candidate $id ($uupDumpUrl)"

    if (-not $preview) {
      if ($candidate.title -notmatch '(?i)\bversion\b') {
        Write-CleanLine "Skipping candidate ${id}: title does not contain 'version'."
        continue
      }

      $isAllowed = ($target.search -like '*preview*') -or ($candidate.title -notlike '*preview*')
      if (-not $isAllowed) {
        Write-CleanLine "Skipping candidate ${id}: preview build does not match request."
        continue
      }
    }

    Write-CleanLine "Getting the $name $id langs metadata"
    $langResult = Invoke-UupDumpApi listlangs @{ id = $id }
    if ($langResult.response.updateInfo.build -ne $candidate.build) {
      throw 'for some reason listlangs returned an unexpected build'
    }

    $candidate | Add-Member -NotePropertyMembers @{
      langs = $langResult.response.langFancyNames
      info  = $langResult.response.updateInfo
    } -Force

    if ($target.ContainsKey('targetRelease')) {
      $targetReleaseProperty = $candidate.info.PSObject.Properties['targetRelease']
      if ($null -ne $targetReleaseProperty) {
        $expectedTargetRelease = "$($target.targetRelease)"
        $actualTargetRelease = "$($targetReleaseProperty.Value)"
        if ($actualTargetRelease -ne $expectedTargetRelease) {
          Write-CleanLine "Skipping candidate ${id}: expected targetRelease=$expectedTargetRelease, got targetRelease=$actualTargetRelease."
          continue
        }
      } elseif ($name -eq 'win11-future-platforms') {
        # The archived Future Platforms series before targetRelease was Canary.
        # Other legacy entries can share a WIF ring with Experimental builds.
        $major = [int]($build.Split('.')[0])
        if ($candidate.info.ring -ne 'Canary' -or $major -lt 29531 -or $major -gt 29648) {
          Write-CleanLine "Skipping candidate ${id}: $build has no targetRelease and is outside the legacy Future Platforms Canary series."
          continue
        }
      }
    }

    $langs = @(Get-ApiItemNames $candidate.langs)
    if ($langs -notcontains $lang) {
      Write-CleanLine "Skipping candidate ${id}: expected lang=$lang, got langs=$($langs -join ',')."
      continue
    }

    Write-CleanLine "Getting the $name $id editions metadata"
    $editionsResult = Invoke-UupDumpApi listeditions @{ id = $id; lang = $lang }
    $candidate | Add-Member -NotePropertyMembers @{ editions = $editionsResult.response.editionFancyNames } -Force

    $editions = @(Get-ApiItemNames $candidate.editions)
    $expectedEdition = Get-EditionName $edition
    if ($editions -notcontains $expectedEdition) {
      Write-CleanLine "Skipping candidate ${id}: expected edition=$expectedEdition, got editions=$($editions -join ',')."
      continue
    }

    $selectedRing = if ($candidate.info -and $candidate.info.ring) {
      "$($candidate.info.ring)"
    }
    else {
      'unknown'
    }

    $allowedRings = @()
    if ($target.ContainsKey('allowedRings')) {
      $allowedRings = @($target.allowedRings | ForEach-Object { "$_".ToUpperInvariant() })
    }
    elseif ($target.ContainsKey('ring')) {
      $allowedRings = @("$($target.ring)".ToUpperInvariant())
    }

    if ($allowedRings.Count -gt 0) {
      $actualRing = $selectedRing.ToUpper()
      if ($actualRing -notin $allowedRings) {
        Write-CleanLine "Skipping candidate ${id}: expected ring $($allowedRings -join '/'), got ring=$actualRing."
        continue
      }
    }

    return [PSCustomObject]@{
      name               = $name
      title              = $candidate.title
      build              = $candidate.build
      ring               = $selectedRing
      id                 = $id
      edition            = $target.edition
      apiUrl             = 'https://api.uupdump.net/get.php?' + (New-QueryString @{ id = $id; lang = $lang; edition = $target.edition })
      downloadUrl        = 'https://uupdump.net/download.php?' + (New-QueryString @{ id = $id; pack = $lang; edition = $target.edition })
      downloadPackageUrl = 'https://uupdump.net/get.php?' + (New-QueryString @{ id = $id; pack = $lang; edition = $target.edition })
    }
  }

  Write-CleanLine "No UUP candidates matched filters for $name."
  return $null
}

# ------------------------------
# Patch uup_download_windows.cmd with sed - quiet aria2 flags
# ------------------------------
function Patch-Aria2-Flags {
  param([string]$CmdPath)
  if (-not (Test-Path $CmdPath)) { return }

  $sed = Get-Command sed -ErrorAction SilentlyContinue
  if ($sed) {
    Write-CleanLine "Patching aria2 flags in $CmdPath using sed."
    # Remove conflicting flags first
    & $sed.Path -ri 's/\s--console-log-level=\w+\b//g; s/\s--summary-interval=\d+\b//g; s/\s--download-result=\w+\b//g; s/\s--enable-color=\w+\b//g; s/\s-(q|quiet(=\w+)?)\b//g' $CmdPath
    # Inject quiet set right after "%aria2%"
    & $sed.Path -ri 's@("%aria2%"\s+)@\1--quiet=true --console-log-level=error --summary-interval=0 --download-result=hide --enable-color=false @g' $CmdPath
    return
  }

  # Fallback: PowerShell regex (preserves UTF-16LE)
  Write-CleanLine "sed not found. Patching aria2 flags in $CmdPath using PowerShell fallback."
  $bytes   = [System.IO.File]::ReadAllBytes($CmdPath)
  $content = [System.Text.Encoding]::Unicode.GetString($bytes)

  $patternsToRemove = @(
    '\s--console-log-level=\w+\b',
    '\s--summary-interval=\d+\b',
    '\s--download-result=\w+\b',
    '\s--enable-color=\w+\b',
    '\s-(?:q|quiet(?:=\w+)?)\b'
  )
  foreach ($re in $patternsToRemove) {
    $content = [regex]::Replace($content, $re, '', 'IgnoreCase, CultureInvariant')
  }
  $inject = '--quiet=true --console-log-level=error --summary-interval=0 --download-result=hide --enable-color=false '
  $content = [regex]::Replace($content, '("%aria2%"\s+)', ('$1' + $inject), 'IgnoreCase, CultureInvariant')

  $newBytes = [System.Text.Encoding]::Unicode.GetBytes($content)
  [System.IO.File]::WriteAllBytes($CmdPath, $newBytes)
}

function Get-WindowsIso($name, $destinationDirectory) {
  $target = $TARGETS[$name]
  $iso = Get-UupDumpIso $name $target
  if (-not $iso) { throw "Can't find UUP for $name ($($target.search)), lang=$lang." }

  $selectedRing = if ($iso.PSObject.Properties.Name -contains 'ring' -and $iso.ring) { "$($iso.ring)".ToUpper() } else { 'UNKNOWN' }
  $selectedInfo = "id=$($iso.id); build=$($iso.build); ring=$selectedRing; title=$($iso.title)"
  Write-CleanLine "Selected UUP candidate: $selectedInfo"

  # convert-UUP.cmd disables the optional component starting at build 27965.
  $buildMajor = [int]($iso.build.Split('.')[0])
  $enableNetFx3 = $netfx3 -and $buildMajor -lt 27965
  $netFx3Status = if ($enableNetFx3) {
    'Requested in ConvertConfig.ini'
  } elseif ($netfx3) {
    Write-Host "::warning::Skipping NetFx3 on build $($iso.build). UUP integration requires a build below 27965."
    "Skipped (unsupported on build $($iso.build))"
  } else {
    'Off'
  }

  if (-not $preview) {
    if ($iso.title -match '(?i)version\s*([0-9A-Za-z\.\-]+)') {
      $verbuild = $matches[1]
    } else {
      $verbuild = "$($iso.build)"
      Write-CleanLine "WARN: Could not parse version from title. Falling back to build: $verbuild"
    }
  } else {
    $verbuild = if ($target.ContainsKey('displayVersion')) {
      "$($target.displayVersion)"
    } else {
      "$($target.ring)".ToUpperInvariant()
    }
  }

  $buildDirectory               = "$destinationDirectory/$name"
  $destinationIsoPath           = "$buildDirectory.iso"
  $destinationIsoMetadataPath   = "$destinationIsoPath.json"

  if (Test-Path $buildDirectory) { Remove-Item -Force -Recurse $buildDirectory | Out-Null }
  New-Item -ItemType Directory -Force $buildDirectory | Out-Null

  Write-CleanLine "Selected edition: $($iso.edition)"
  $title = "$name $($iso.edition) $($iso.build)"

  Write-CleanLine "Downloading the UUP dump download package for $title from $($iso.downloadPackageUrl)"
  $downloadPackageBody = @{ autodl=2; updates=1; cleanup=1 }
  Invoke-WebRequest -Method Post -Uri $iso.downloadPackageUrl -Body $downloadPackageBody -OutFile "$buildDirectory.zip" | Out-Null
  Expand-Archive "$buildDirectory.zip" $buildDirectory

  $preparedAnswerPath = Join-Path $PSScriptRoot 'scripts\autounattend.xml'
  New-BuildAnswerFile -OutputPath $preparedAnswerPath

  $customAppsSource = Join-Path $PSScriptRoot 'CustomAppsList.txt'
  $customAppsDest   = "$buildDirectory\CustomAppsList.txt"

  if (Test-Path $customAppsSource) { Write-CleanLine "Copying CustomAppsList.txt to build directory..."; Copy-Item -Path $customAppsSource -Destination $customAppsDest -Force } else { Write-CleanLine "WARNING: CustomAppsList.txt not found, skipping." }

  $convertConfig = (Get-Content $buildDirectory/ConvertConfig.ini) `
    -replace '^(AutoStart\s*)=.*','$1=1' `
    -replace '^(AutoExit\s*)=.*','$1=1' `
    -replace '^(AddUpdates\s*)=.*','$1=1' `
    -replace '^(ResetBase\s*)=.*','$1=1' `
    -replace '^(Cleanup\s*)=.*','$1=1' `
    -replace '^NetFx3\s*=.*', "NetFx3=$([int]$enableNetFx3)" `
    -replace '^(SkipApps\s*)=.*','$1=0' `
    -replace '^(StubAppsFull\s*)=.*','$1=1' `
    -replace '^(CustomList\s*)=.*','$1=1' `
    -replace '^(SkipEdge\s*)=.*','$1=1' `
    -replace '^(UpdtBootFiles\s*)=.*','$1=1' `
    -replace '^(SkipISO\s*)=.*','$1=1'

  $tag = ""
  if ($esd) { $convertConfig = $convertConfig -replace '^(wim2esd\s*)=.*', '$1=1'; $tag += ".E" }
  if ($enableNetFx3) { $tag += ".N" }
  Set-Content -Encoding ascii -Path $buildDirectory/ConvertConfig.ini -Value $convertConfig

  $requiredConvertSettings = [ordered]@{
    AutoStart     = '1'
    AutoExit      = '1'
    AddUpdates    = '1'
    Cleanup       = '1'
    ResetBase     = '1'
    SkipApps      = '0'
    StubAppsFull  = '1'
    CustomList    = '1'
    SkipEdge      = '1'
    UpdtBootFiles = '1'
    SkipISO       = '1'
  }
  if ($esd) { $requiredConvertSettings['wim2esd'] = '1' }
  if ($enableNetFx3) { $requiredConvertSettings['NetFx3'] = '1' }
  foreach ($setting in $requiredConvertSettings.GetEnumerator()) {
    $pattern = '^{0}\s*=\s*{1}\s*$' -f [regex]::Escape($setting.Key), [regex]::Escape($setting.Value)
    if (-not (Select-String -LiteralPath "$buildDirectory/ConvertConfig.ini" -Pattern $pattern -Quiet)) {
      throw "Downloaded UUP converter does not expose the required $($setting.Key)=$($setting.Value) setting in ConvertConfig.ini."
    }
  }

  Write-CleanLine "Preparing the $title Windows media inside the $buildDirectory directory"
  $downloadExitCode = $null
  Push-Location $buildDirectory
  try {
    # Patch aria2 flags in the batch before running it
    Patch-Aria2-Flags -CmdPath (Join-Path $buildDirectory 'uup_download_windows.cmd')

    # Raw log path
    $rawLog = Join-Path $env:RUNNER_TEMP "uup_dism_aria2_raw.log"

    & {
      powershell cmd /c uup_download_windows.cmd 2>&1 |
        Tee-Object -FilePath $rawLog |
        ForEach-Object {
          $raw = [string]$_
          if ([string]::IsNullOrEmpty($raw)) { return }
          foreach ($crChunk in ($raw -split "`r")) {
            foreach ($line in ($crChunk -split "`n")) {
              if ($line -eq $null) { continue }
              # Detect operation/tool boundaries before consuming any progress on the line.
              Update-ProgressContext $line
              if (-not (Process-ProgressLine $line)) {
                Write-CleanLine $line
              }
            }
          }
        }
    }
    $downloadExitCode = $LASTEXITCODE
  }
  finally {
    Pop-Location
  }

  if ($downloadExitCode) {
    Write-Host "::warning title=Build failed::Dumping last 1500 raw log lines"
    Get-Content $rawLog -Tail 1500 | Write-Host
    throw "uup_download_windows.cmd failed with exit code $downloadExitCode"
  }

  # Some converter runs suppress the banner. Read the extracted script before cleanup.
  if (-not $script:ConverterVersion) {
    $converterPath = Join-Path $buildDirectory 'convert-UUP.cmd'
    foreach ($line in (Get-Content -LiteralPath $converterPath -TotalCount 40 -Encoding ascii -ErrorAction SilentlyContinue)) {
      if ($line -match '^\s*@?set\s+"?uivr=(v[0-9][a-z0-9._-]{0,31})"?\s*$') {
        $script:ConverterVersion = $Matches[1]
        break
      }
    }
  }
  if (-not $script:ConverterVersion) {
    $script:ConverterVersion = 'Unknown'
    Write-Host '::warning::Could not identify the UUP converter version.'
  }
  Write-CleanLine "UUP converter version: $script:ConverterVersion"

  $mediaDirectories = @(Get-ChildItem -LiteralPath $buildDirectory -Directory | Where-Object {
    Test-Path -LiteralPath (Join-Path $_.FullName 'sources\boot.wim') -PathType Leaf
  })
  if ($mediaDirectories.Count -ne 1) {
    throw "Expected one prepared ISO media directory; found $($mediaDirectories.Count)."
  }

  $mediaDirectory = $mediaDirectories[0]
  Copy-Item -LiteralPath $preparedAnswerPath -Destination (Join-Path $mediaDirectory.FullName 'autounattend.xml') -Force
  $IsoName = "$($mediaDirectory.Name).ISO"
  $preparedMediaPath = $null
  $fullIsoPath = $null
  $isoChecksum = $null

  if ($PrepareMediaOnly) {
    $preparedMediaPath = "$buildDirectory.media"
    if (Test-Path -LiteralPath $preparedMediaPath) {
      throw "Prepared media destination already exists: $preparedMediaPath"
    }

    Write-CleanLine "Keeping prepared Windows media for Tiny11 without creating an intermediate ISO"
    Move-Item -LiteralPath $mediaDirectory.FullName -Destination $preparedMediaPath
    $preparedMediaPath = (Resolve-Path -LiteralPath $preparedMediaPath).Path
  } else {
    $sourceIsoPath = "$($mediaDirectory.FullName).ISO"
    $cdimagePath = Join-Path $buildDirectory 'bin\cdimage.exe'
    . (Join-Path $PSScriptRoot 'scripts\iso-boot.ps1')
    $bootData = Get-IsoBootData -MediaPath $mediaDirectory.FullName -Architecture $architecture
    $volumePrefix = if ($edition -eq 'home') { 'CCRA' } else { 'CPRA' }
    $volumeArch = if ($architecture -eq 'arm64') { 'A64' } else { 'X64' }
    $volumeLabel = "${volumePrefix}_${volumeArch}FRE_$($lang.ToUpperInvariant())_DV9"

    Write-CleanLine "Creating ISO with embedded autounattend.xml"
    & $cdimagePath $bootData -o -m -u2 -udfver102 "-l$volumeLabel" $mediaDirectory.FullName $sourceIsoPath
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $sourceIsoPath -PathType Leaf)) {
      throw "cdimage.exe failed to create $sourceIsoPath"
    }

    $isoFiles = @(Resolve-Path "$buildDirectory/*.iso" -ErrorAction SilentlyContinue)
    if ($isoFiles.Count -eq 0) { throw "No ISO file found in $buildDirectory after build" }
    if ($isoFiles.Count -gt 1) { Write-CleanLine "WARN: Multiple ISO files found in ${buildDirectory}: $($isoFiles -join ', '). Using the first one." }
    $sourceIsoPath = $isoFiles[0]
    $IsoName = Split-Path $sourceIsoPath -leaf

    Write-CleanLine "Deferring checksum generation to the raw GitHub artifact upload."

    Write-CleanLine "Moving the created $sourceIsoPath to $destinationDirectory/$IsoName"
    Move-Item -Force $sourceIsoPath "$destinationDirectory/$IsoName"

    $fullIsoPath = (Resolve-Path "$destinationDirectory/$IsoName").Path
    Remove-Item -LiteralPath "$fullIsoPath.sha256.txt" -Force -ErrorAction SilentlyContinue
  }

  Set-Content -Path $destinationIsoMetadataPath -Value (
    ([PSCustomObject]@{
      name    = $name
      title   = $iso.title
      build   = $iso.build
      version = $verbuild
      netFx3Status = $netFx3Status
      tags    = $tag
      checksum = $isoChecksum
      uupDump = @{
        converterVersion   = $script:ConverterVersion
        id                 = $iso.id
        apiUrl             = $iso.apiUrl
        downloadUrl        = $iso.downloadUrl
        downloadPackageUrl = $iso.downloadPackageUrl
      }
    } | ConvertTo-Json -Depth 99) -replace '\\u0026','&'
  )

  Write-CleanLine "Cleaning up build directory to save space..."
  Remove-Item -Force -Recurse $buildDirectory -ErrorAction SilentlyContinue

  if ($PrepareMediaOnly) {
    Write-Output "UUP_ISO_NAME=$IsoName" | Out-File -FilePath $env:GITHUB_ENV -Encoding utf8 -Append
    Write-Output "UUP_MEDIA_PATH=$preparedMediaPath" | Out-File -FilePath $env:GITHUB_ENV -Encoding utf8 -Append
  } else {
    Write-Output "ISO_NAME=$IsoName" | Out-File -FilePath $env:GITHUB_ENV -Encoding utf8 -Append
    Write-Output "ISO_PATH=$fullIsoPath" | Out-File -FilePath $env:GITHUB_ENV -Encoding utf8 -Append
  }
  Write-CleanLine 'All Done.'
}

Get-WindowsIso $windowsTargetName $destinationDirectory
