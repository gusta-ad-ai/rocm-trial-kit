# ROCmおためしキット（試作 0.3）
# Radeon の Windows PC で、llama.cpp の ROCm 版と Vulkan 版のどちらが速いかを手持ちのモデルで測り、速いほうでチャットを開く
# PC の設定（環境変数・レジストリ）は変えない。このフォルダを消せば元に戻る
param(
  [ValidateSet('all', 'check', 'setup', 'bench', 'chat')][string]$Mode = 'all',
  [string]$Model = '',
  [ValidateSet('auto', 'rocm', 'vulkan')][string]$Backend = 'auto',
  [int]$Rows = 270,          # 比較用の資料の行数（270行で約8千トークン）
  [int]$Ctx = 16384,
  [int]$TimeoutSec = 240,    # 1回の読み込みを待つ上限
  [switch]$Yes,              # 確認を省く
  [switch]$NoBrowser         # ブラウザを開かない（動作確認用）
)
$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$Root = $PSScriptRoot; $Run = Join-Path $Root 'runtime'; $Dl = Join-Path $Root 'downloads'; $Logs = Join-Path $Root 'logs'
foreach ($d in $Run, $Dl, $Logs) { [void](New-Item -ItemType Directory -Force $d) }

# 取得元と照合値は固定する。版を上げるときは、動作を確かめてからここを書き換える
$LemonadeUrl = 'https://github.com/lemonade-sdk/llamacpp-rocm/releases/download/b1421/'
$Packs = @{
  gfx103X = @{ File = 'llama-b1421-windows-rocm-gfx103X-x64.zip'; Sha = '6466e0e8886ba1ae0b5149651c07aa9df144a138cac87d53420b512344764128' }
  gfx110X = @{ File = 'llama-b1421-windows-rocm-gfx110X-x64.zip'; Sha = '751ff4383320a982b46c2251075ddf3789ac13fa4956eac2bcd341e6792fd4d3' }
  gfx120X = @{ File = 'llama-b1421-windows-rocm-gfx120X-x64.zip'; Sha = 'a4da543a68aca36c5a768d5c8af6d3fd0afa223764dd8e47acd24998524423dd' }
}
$Vulkan = @{ File = 'llama-b13095-bin-win-vulkan-x64.zip'; Sha = '395ef4423a89f14d61bf835a731425fc1bbc762c5698ce06cc5611564227e88d'; Url = 'https://github.com/ggml-org/llama.cpp/releases/download/b13095/' }

# モデルを1つも持っていない人向け（Apache 2.0）。改版で中身が変わらないよう、版まで固定する
$Small = @{ File = 'Qwen3.5-4B-Q4_K_M.gguf'; Sha = '00fe7986ff5f6b463e62455821146049db6f9313603938a70800d1fb69ef11a4'
  Url = 'https://huggingface.co/unsloth/Qwen3.5-4B-GGUF/resolve/e87f176479d0855a907a41277aca2f8ee7a09523/' }
$Page = 'https://huggingface.co/unsloth/Qwen3.5-4B-GGUF'

$Names = @{ rocm = 'ROCm'; vulkan = 'Vulkan' }
function Say($t, $c = 'Gray') { Write-Host $t -ForegroundColor $c }
# 日本語入力のまま打った全角の「ｙ」「３」も受け付ける
function Read-In($q) { ("$(Read-Host $q)".Normalize('FormKC') -replace '[^\w]', '').ToLower() }
function Stop-Kit($t) { Say ''; Say "中止: $t" Red; exit 1 }

function Get-Gpu {
  # 登録簿には外した古いGPUも残るため、いま挿さっているものだけを見る
  $now = @(Get-CimInstance Win32_VideoController | Where-Object { $_.PNPDeviceID -like 'PCI\VEN_1002*' })
  if (!$now) { Stop-Kit 'Radeon が見つかりません。このキットは AMD の GPU 専用です' }
  $reg = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\0*' -ErrorAction SilentlyContinue
  $list = foreach ($g in $now) {
    $r = @($reg | Where-Object { $_.MatchingDeviceId -and $g.PNPDeviceID -like ($_.MatchingDeviceId + '*') })[0]
    $pack = switch -Regex ($g.Name) {
      'RX 6[4-9]\d0(?!M|S)' { 'gfx103X'; break }
      'RX 7[6-9]\d0(?!M|S)' { 'gfx110X'; break }
      'RX 90[67]0(?!M|S)' { 'gfx120X'; break }
      default { '' }
    }
    [pscustomobject]@{ Name = $g.Name; Driver = $g.DriverVersion; VramMiB = [int]($r.'HardwareInformation.qwMemorySize' / 1MB); Pack = $pack }
  }
  @($list | Sort-Object VramMiB -Descending)[0]
}

function Get-Vram {
  # 使用中の専用VRAM（MiB）。読めない環境では -1
  try { [int](((Get-Counter '\GPU Adapter Memory(*)\Dedicated Usage').CounterSamples | Measure-Object CookedValue -Maximum).Maximum / 1MB) } catch { -1 }
}

function Get-Checked($file, $sha, $url) {
  # 取得して照合する。合わないものは使わない
  $to = Join-Path $Dl $file
  if ((Test-Path $to) -and (Get-FileHash $to -Algorithm SHA256).Hash -eq $sha) { return $to }
  Say "  取得: $url$file"
  & "$env:SystemRoot\System32\curl.exe" -fL --retry 3 --progress-bar -o $to ($url + $file)
  if ($LASTEXITCODE) { Stop-Kit "ダウンロードに失敗しました（curl $LASTEXITCODE）。通信を確かめて、もう一度実行してください" }
  if ((Get-FileHash $to -Algorithm SHA256).Hash -ne $sha) { Stop-Kit "$file の照合値が合いません。壊れているか、差し替えられた可能性があるため使いません" }
  $to
}

function Get-SmallModel($gpu) {
  Say ''; Say 'VRAM に収まる GGUF モデルが見つかりませんでした' Yellow
  Say '  すでに持っている場合は、GGUF ファイルを「ROCmおためし.cmd」へドラッグしてください'
  if ($gpu.VramMiB -lt 5000) { Stop-Kit 'VRAM が 6 GB より少ないため、おためし用モデルも収まりません' }
  Say '  持っていない場合は、おためし用の小さいモデルをここで取得できます'
  Say "    Qwen3.5-4B（4bit、約 2.7 GB、Apache 2.0 ライセンス）" Green
  Say "    配布ページ: $Page"
  if ((Get-PSDrive ($Root.Substring(0, 1))).Free / 1GB -lt 4) { Stop-Kit '空き容量が 4 GB 必要です' }
  if (!$Yes -and (Read-In '取得しますか？ (y/n)') -notlike 'y*') { Say 'モデルは取得せずに終わりました'; exit 0 }
  $to = Join-Path $Root 'models'; [void](New-Item -ItemType Directory -Force $to)
  Move-Item -LiteralPath (Get-Checked $Small.File $Small.Sha $Small.Url) $to -Force
  Join-Path $to $Small.File
}

function Install-Pack($name, $file, $sha, $url) {
  $dir = Join-Path $Run $name; $mark = Join-Path $dir '.ok'
  if ((Test-Path $mark) -and (Get-Content $mark) -eq $sha) { return $dir }
  $zip = Get-Checked $file $sha $url
  if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
  [void](New-Item -ItemType Directory $dir)
  & "$env:SystemRoot\System32\tar.exe" -xf $zip -C $dir
  if ($LASTEXITCODE) { Stop-Kit "$file を展開できません。空き容量を確かめてください" }
  Set-Content $mark $sha -Encoding ascii; $dir
}

function Get-Exe($dir) {
  $e = @(Get-ChildItem $dir -Recurse -Filter 'llama-server.exe')[0]
  if (!$e) { Stop-Kit "$dir に llama-server.exe がありません" }; $e.FullName
}

function Test-Backend($exe, $tag) {
  # GPU を認識しているか。認識しないまま CPU で動く失敗を、ここで止める
  $o = & cmd.exe /c "`"$exe`" --list-devices 2>&1" | Out-String
  $m = [regex]::Match($o, "(?m)^\s*($tag\d+:.*)$"); if ($m.Success) { $m.Groups[1].Value.Trim() } else { '' }
}

function Select-Model($gpu) {
  if ($Model) { if (!(Test-Path -LiteralPath $Model)) { Stop-Kit "モデルが見つかりません: $Model" }; return (Get-Item -LiteralPath $Model).FullName }
  $dirs = @("$env:USERPROFILE\.lmstudio\models", (Join-Path $Root 'models'))
  $cfg = "$env:USERPROFILE\.lmstudio\settings.json"
  if (Test-Path $cfg) { try { $dirs += (Get-Content $cfg -Raw -Encoding UTF8 | ConvertFrom-Json).downloadsFolder } catch {} }
  $max = ($gpu.VramMiB - 2300) * 1MB  # 画面表示と会話履歴のぶんを残す
  $all = @($dirs | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique | ForEach-Object { Get-ChildItem $_ -Recurse -Filter *.gguf -ErrorAction SilentlyContinue } |
    Where-Object { $_.Name -notmatch 'mmproj|-of-\d+' -and $_.Length -gt 300MB } | Sort-Object Length)
  $fit = @($all | Where-Object { $_.Length -le $max })
  if (!$fit) { return Get-SmallModel $gpu }
  # おすすめ = VRAM の半分までに収まる中でいちばん大きいモデル。印は「いま空いている VRAM」で決める
  $base = [math]::Max((Get-Vram), 0); $rec = 0
  for ($i = 0; $i -lt $fit.Count; $i++) { if ($fit[$i].Length / 1MB -le $gpu.VramMiB / 2) { $rec = $i } }
  Say ''; Say '使うモデルを選んでください' Cyan
  for ($i = 0; $i -lt $fit.Count; $i++) {
    $mb = $fit[$i].Length / 1MB; $line = '  {0}: {1}（{2:N1} GiB）' -f ($i + 1), $fit[$i].Name, ($mb / 1024)
    if ($mb + $base + 2000 -gt $gpu.VramMiB) { Say "$line  VRAMぎりぎり（遅くなる・止まることあり）" Yellow } elseif ($i -eq $rec) { Say "$line  【おすすめ】" Green } else { Say $line }
  }
  if ($Mode -ne 'chat') { Say ''; Say 'このあと Vulkan と ROCm で順番に同じ資料を読ませ、待ち時間を比べます（1〜5分。その間、画面はほとんど動きません）' }
  $in = Read-In "番号（Enter だけなら $($rec + 1)）"; $n = $rec + 1
  if ($in -and (![int]::TryParse($in, [ref]$n) -or $n -lt 1 -or $n -gt $fit.Count)) { Stop-Kit '番号が正しくありません' }
  $fit[$n - 1].FullName
}

function Start-Server($exe, $model, $tag) {
  $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
  $log = Join-Path $Logs ("{0}-{1:HHmmss}.log" -f $tag, (Get-Date))
  $a = "-m `"$model`" -ngl 99 -c $Ctx -fa on -ctk q8_0 -ctv q4_0 -np 1 --jinja --host 127.0.0.1 --port $port"
  # 同じ窓で動かす。窓を×で閉じたときにサーバーも一緒に終わり、VRAM を占有し続けない
  $p = Start-Process $exe $a -WorkingDirectory (Split-Path $exe) -NoNewWindow -PassThru -RedirectStandardError $log -RedirectStandardOutput "$log.out"
  $end = (Get-Date).AddSeconds(180)
  while ((Get-Date) -lt $end) {
    if ($p.HasExited) { return @{ Error = "起動に失敗しました（記録: $log）" } }
    try { if ((Invoke-WebRequest "http://127.0.0.1:$port/health" -UseBasicParsing -TimeoutSec 2).StatusCode -eq 200) { return @{ P = $p; Port = $port; Log = $log } } } catch {}
    Start-Sleep -Milliseconds 500
  }
  Stop-Process -Id $p.Id -Force; @{ Error = "3分待っても起動しませんでした（記録: $log）" }
}

function New-Doc {
  $r = [Random]::new(7); $t = [Collections.Generic.List[string]]::new()
  for ($i = 0; $i -lt $Rows; $i++) { $t.Add(('{0:d4}行目: 架空店舗{1}の来客は{2}人、売上は{3}千円。' -f $i, $r.Next(100, 999), $r.Next(10, 99), $r.Next(100, 999))) }
  $t.Insert([int]($Rows * .6), '【重要】照合コードAは KX-4827 です。'); ($t -join "`n") + "`n`n上の資料から、照合コードAだけを答えてください。"
}

function Measure-Backend($exe, $model, $tag, $label) {
  $base = Get-Vram; Say "  $label で測っています（最大 $([math]::Ceiling($TimeoutSec / 60)) 分）..."
  $s = Start-Server $exe $model $tag; if ($s.Error) { return [pscustomobject]@{ Label = $label; Tag = $tag; Ok = $false; Note = $s.Error } }
  try {
    $used = (Get-Vram) - $base
    # 生成速度は短い答えでは正しく測れないので、128トークンを別に生成させる
    $g = $null; $gb = @{ prompt = '日本の四季について、順番に詳しく説明します。'; n_predict = 128; ignore_eos = $true; temperature = 0; cache_prompt = $false } | ConvertTo-Json
    $body = @{ messages = @(@{ role = 'user'; content = (New-Doc) }); temperature = 0; max_tokens = 200; cache_prompt = $false; chat_template_kwargs = @{ enable_thinking = $false } } | ConvertTo-Json -Depth 6
    try { $j = Invoke-RestMethod "http://127.0.0.1:$($s.Port)/v1/chat/completions" -Method Post -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec $TimeoutSec
      $g = Invoke-RestMethod "http://127.0.0.1:$($s.Port)/completion" -Method Post -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($gb)) -TimeoutSec 60 }
    catch { return [pscustomobject]@{ Label = $label; Tag = $tag; Ok = $false; Note = "途中で止まったか、$TimeoutSec 秒を超えました（記録: $($s.Log)）" } }
    $note = ''; if ($base -ge 0 -and $used -lt ((Get-Item -LiteralPath $model).Length / 1MB) * 0.5) { $note = 'GPU がほとんど使われていません。CPU で動いている可能性があります' }
    [pscustomobject]@{ Label = $label; Tag = $tag; Ok = $true; Tokens = $j.timings.prompt_n; ReadSec = [math]::Round($j.timings.prompt_ms / 1000, 1); GenTps = [math]::Round($g.timings.predicted_per_second, 1)
      Right = ("$($j.choices[0].message.content)" -match 'KX-4827'); BaseMiB = $base; Note = $note }
  } finally { if (!$s.P.HasExited) { Stop-Process -Id $s.P.Id -Force; $s.P.WaitForExit(15000) | Out-Null }; Start-Sleep 3 }
}

function Show-Result($res) {
  $ok = @($res | Where-Object { $_.Ok } | Sort-Object ReadSec); $ng = @($res | Where-Object { !$_.Ok })
  Say ''; Say '=== 結果 ===' Cyan
  if ($ok.Count -eq 2) {
    $x = $ok[1].ReadSec / [math]::Max($ok[0].ReadSec, .1)
    if ($x -lt 1.1) { Say '  どちらもほぼ同じ速さです。いま使っているほうのままで問題ありません' Green }
    else { Say ('  このPCでは {0} がおすすめです' -f $ok[0].Label) Green; Say ('  長い資料の待ち時間: {0} 秒 → {1} 秒（{2:N1} 倍速い）' -f $ok[1].ReadSec, $ok[0].ReadSec, $x) Green }
  } elseif ($ok.Count -eq 1) { Say ('  最後まで動いたのは {0} だけでした（長い資料の待ち時間 {1} 秒）' -f $ok[0].Label, $ok[0].ReadSec) Green }
  Say ''; Say '  くわしい結果'
  foreach ($r in $res) {
    if (!$r.Ok) { Say ('    {0}: 失敗。{1}' -f $r.Label, $r.Note) Red; continue }
    Say ('    {0}: 資料を読む {1} 秒 / 文章を書く速さ {2} / 資料の内容を{3}' -f $r.Label, $r.ReadSec, $r.GenTps, $(if ($r.Right) { '正しく答えた' } else { '答えられたか確認できず' }))
    if ($r.Note) { Say "      $($r.Note)" Yellow }
  }
  if ($ok) { Say ('    注: 資料は約 {0:N0} トークン。書く速さは1秒あたりのトークン数（1トークンは日本語でおよそ1〜2文字）' -f $ok[0].Tokens) }
  Say '    注: 1回だけの測定です。1割ほどの差は、たまたまの範囲です'
}

# ---- 1. 診断 ----
Say '=== ROCmおためしキット（試作 0.3） ===' Cyan
$gpu = Get-Gpu; $base = Get-Vram; $free = (Get-PSDrive ($Root.Substring(0, 1))).Free / 1GB
Say "GPU      : $($gpu.Name)（VRAM $([math]::Round($gpu.VramMiB / 1024)) GB、ドライバー $($gpu.Driver)）"
Say "使用中   : $base MiB / 空き容量: $([math]::Round($free)) GB"
if (!$gpu.Pack) { Say 'ROCm版   : この GPU 用の部品は用意していません。Vulkan をそのまま使うのが確実です' Yellow; exit 0 }
Say "ROCm版   : $($gpu.Pack) 用を使います"
$tested = $gpu.Name -match 'RX 6800(?! XT)'
if (!$tested) { Say '未確認   : 作者が実機で確かめたのは RX 6800 だけです。この GPU では動かない可能性があります' Yellow }
if ($base -gt 1500) { Say '注意     : 他のアプリが VRAM を使っています。ブラウザやゲームを閉じると、結果が安定します' Yellow }
if ($Mode -eq 'check') { exit 0 }

# ---- 2. 準備 ----
# 実行ファイルが使う Microsoft の部品。無いと「GPU を認識しない」ように見えてしまうため、先に確かめる
$vc = @('msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll' | Where-Object { !(Test-Path "$env:SystemRoot\System32\$_") })
if ($vc) { Stop-Kit "Microsoft Visual C++ 再頒布可能パッケージ（x64）が必要です。次の公式ページから入れて、もう一度実行してください`n      https://aka.ms/vs/17/release/vc_redist.x64.exe" }
Say ''; Say '--- 準備 ---' Cyan
$pk = $Packs[$gpu.Pack]
$need = !(Test-Path (Join-Path $Run "rocm-$($gpu.Pack)\.ok")) -or !(Test-Path (Join-Path $Run 'vulkan\.ok'))
if ($need) {
  if ($free -lt 6) { Stop-Kit '空き容量が 6 GB 必要です' }
  if (!$Yes -and (Read-In '公式の公開元（GitHub）から約 0.6 GB を取得します。続けますか？ (y/n)') -notlike 'y*') { Say '何も取得せずに終わりました'; exit 0 }
}
$exe = @{ rocm = Get-Exe (Install-Pack "rocm-$($gpu.Pack)" $pk.File $pk.Sha $LemonadeUrl); vulkan = Get-Exe (Install-Pack 'vulkan' $Vulkan.File $Vulkan.Sha $Vulkan.Url) }
$dev = @{ rocm = Test-Backend $exe.rocm 'ROCm'; vulkan = Test-Backend $exe.vulkan 'Vulkan' }
foreach ($b in 'rocm', 'vulkan') { if ($dev[$b]) { Say "  認識OK  $($dev[$b])" Green } else { Say "  認識NG  $($Names[$b]) 版は GPU を見つけられません" Red } }
if (!$dev.rocm -and !$dev.vulkan) { Stop-Kit 'どちらも GPU を認識しません。AMD のドライバーを更新してください' }
if ($Mode -eq 'setup') { exit 0 }

# ---- 3. 比較 ----
$file = Select-Model $gpu; $pick = $Backend; $saved = Join-Path $Root 'last-result.json'
$sum = (Get-Item -LiteralPath $file).Length / 1MB + [math]::Max((Get-Vram), 0) + 1000  # 会話履歴と計算用に約1GB
if ($sum -gt $gpu.VramMiB) { Say ''; Say ('注意: このモデルは VRAM に収まりきらない見込みです（合計 約{0:N1} GiB / 搭載 {1:N1} GiB）。極端に遅くなるか、途中で止まることがあります。他のアプリを閉じるか、小さいモデルにしてください' -f ($sum / 1024), ($gpu.VramMiB / 1024)) Yellow }
if ($Mode -ne 'chat') {
  Say ''; Say "--- 比較: $(Split-Path $file -Leaf) ---" Cyan
  $res = @(foreach ($b in 'vulkan', 'rocm') { if ($dev[$b]) { Measure-Backend $exe[$b] $file $b $Names[$b] } })
  Show-Result $res
  $ok = @($res | Where-Object { $_.Ok } | Sort-Object ReadSec); if (!$ok) { Stop-Kit 'どちらも完走しませんでした。小さいモデルで試してください' }
  @{ date = (Get-Date -Format s); gpu = $gpu; model = (Split-Path $file -Leaf); ctx = $Ctx; rows = $Rows; results = $res; pick = $ok[0].Tag } | ConvertTo-Json -Depth 6 | Set-Content $saved -Encoding UTF8
  if (!$tested) { Say "`n  この GPU での結果はまだ集まっていません。$saved に保存しました（GPU名・ドライバー・モデルのファイル名・測定値だけ。自動では送りません）" Yellow }
  if ($pick -eq 'auto') { $pick = $ok[0].Tag }
  if ($Mode -eq 'bench') { exit 0 }
  if (!$Yes -and (Read-In "`n$($Names[$pick]) でチャットを開きますか？ (y/n)") -notlike 'y*') { exit 0 }
}
# ---- 4. 起動 ----
if ($pick -eq 'auto') { $pick = if (Test-Path $saved) { (Get-Content $saved -Raw -Encoding UTF8 | ConvertFrom-Json).pick } elseif ($dev.rocm) { 'rocm' } else { 'vulkan' } }
Say ''; Say "$($Names[$pick]) で起動しています..." Cyan
$s = Start-Server $exe[$pick] $file $pick; if ($s.Error) { Stop-Kit $s.Error }
try {
  if (!$NoBrowser) { Start-Process "http://127.0.0.1:$($s.Port)/" }
  Say "チャットを開きました: http://127.0.0.1:$($s.Port)/（このPCの中だけで動きます）" Green
  [void](Read-Host '終わるときは、この画面で Enter を押してください')
} finally { if (!$s.P.HasExited) { Stop-Process -Id $s.P.Id -Force; [void]$s.P.WaitForExit(15000) }; Say '終了しました' }
