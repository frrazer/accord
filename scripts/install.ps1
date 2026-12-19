$ErrorActionPreference = 'Stop'
Push-Location (Split-Path $PSScriptRoot -Parent)
try {
    foreach ($tool in 'rojo','wally','stylua','wally-package-types','luau-lsp') {
        if (Get-Command $tool -ErrorAction SilentlyContinue) {
            & $tool --version
            if (-not $LASTEXITCODE) { continue }
        }
        aftman install
        if ($LASTEXITCODE) { throw 'Aftman install failed' }
        break
    }
    if (-not (Get-Command lune -ErrorAction SilentlyContinue)) {
        rokit install
        if ($LASTEXITCODE) { throw 'Rokit install failed' }
    }
    lune setup
    if ($LASTEXITCODE) { throw 'Lune types failed' }
    if (-not (Test-Path -LiteralPath globalTypes.d.luau)) {
        Invoke-WebRequest -UseBasicParsing 'https://raw.githubusercontent.com/JohnnyMorganz/luau-lsp/main/scripts/globalTypes.d.luau' -OutFile globalTypes.d.luau
    }
    wally install
    if ($LASTEXITCODE) { throw 'Wally install failed' }
    rojo sourcemap dev.project.json --output sourcemap.json
    if ($LASTEXITCODE) { throw 'Sourcemap failed' }
    foreach ($folder in 'Packages','ServerPackages') {
        if (Test-Path -LiteralPath $folder) {
            wally-package-types --sourcemap sourcemap.json "$folder/"
            if ($LASTEXITCODE) { throw 'Package types failed' }
        }
    }
} finally {
    Pop-Location
}
