param([switch]$Json)
$core = Join-Path $PSScriptRoot 'RDS_Grace_Reset.ps1'
if ($Json) { & $core -Action Check -Quiet } else { & $core -Action Check }
exit $LASTEXITCODE
