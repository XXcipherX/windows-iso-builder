# Keep the Windows writers and the Linux validator in sync.
function Get-X64BootFiles {
    param([switch]$IncludeBios)

    'boot/boot.sdi'
    'efi/boot/bootx64.efi'
    'efi/microsoft/boot/bcd'
    'sources/boot.wim'
    if ($IncludeBios) {
        'boot/etfsboot.com'
        'bootmgr'
        'boot/bcd'
    }
}

function Assert-IsoBootFile([string]$Path) {
    $file = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($file.PSIsContainer -or $file.Length -eq 0) {
        throw "Expected a non-empty boot file at $Path"
    }
}

# Both Windows workers create the ISO themselves because UUP uses SkipISO=1.
function Get-IsoBootData {
    param(
        [Parameter(Mandatory)]
        [string]$MediaPath,

        [Parameter(Mandatory)]
        [ValidateSet('x64', 'arm64')]
        [string]$Architecture
    )

    $efi = Join-Path $MediaPath 'efi\microsoft\boot\efisys.bin'
    Assert-IsoBootFile $efi

    if ($Architecture -eq 'x64') {
        $bios = Join-Path $MediaPath 'boot\etfsboot.com'
        $hasBios = Test-Path -LiteralPath $bios -ErrorAction Stop
        foreach ($entry in (Get-X64BootFiles -IncludeBios:$hasBios)) {
            Assert-IsoBootFile (Join-Path $MediaPath $entry)
        }
        if ($hasBios) {
            Write-Host 'ISO boot entries: BIOS and UEFI'
            return "-bootdata:2#p0,e,b$bios#pEF,e,b$efi"
        }
    }

    Write-Host 'ISO boot entries: UEFI only'
    return "-bootdata:1#pEF,e,b$efi"
}
