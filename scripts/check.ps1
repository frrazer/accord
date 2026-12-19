$ErrorActionPreference = 'Stop'
Push-Location (Split-Path $PSScriptRoot -Parent)
try {
    if (-not (Test-Path -LiteralPath globalTypes.d.luau)) { throw 'Run ./scripts/install.ps1 first' }
    stylua src tests Run.luau Stress.luau
    if ($LASTEXITCODE) { throw 'Format failed' }
    foreach ($file in (Get-ChildItem src,tests,Run.luau,Stress.luau -Recurse -File -Filter '*.luau')) {
        $lines = Get-Content -LiteralPath $file.FullName
        if ($lines[0] -ne '--!strict' -or ($lines | Select-Object -Skip 1 | Select-String -Pattern '--')) {
            throw "Check strict mode and comments in $file"
        }
    }
    rojo sourcemap dev.project.json --output sourcemap.json
    if ($LASTEXITCODE) { throw 'Sourcemap failed' }
    luau-lsp analyze --definitions=globalTypes.d.luau --sourcemap=sourcemap.json ./src ./tests ./Run.luau ./Stress.luau
    if ($LASTEXITCODE) { throw 'Luau analysis failed' }
    lune run Run.luau
    if ($LASTEXITCODE) { throw 'Tests failed' }
    New-Item -ItemType Directory -Force dist | Out-Null
    rojo build default.project.json --output dist/Accord.rbxm
    if ($LASTEXITCODE) { throw 'Model build failed' }
    rojo build dev.project.json --output dist/AccordDev.rbxlx
    if ($LASTEXITCODE) { throw 'Development build failed' }
    wally package --output dist/accord.zip
    if ($LASTEXITCODE) { throw 'Package failed' }
} finally {
    Pop-Location
}
