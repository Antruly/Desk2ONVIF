#Requires -Version 5.1
<#
  启动 Desk2ONVIF：把本机桌面模拟成一台 ONVIF Profile S 摄像机。

  从 start.bat 双击进来，或者自己带参数跑：

      .\start.ps1                          # 配置里的端口（没有配置时 554 / 8080）+ ONVIF
      .\start.ps1 -LocalOnly               # 只监听 127.0.0.1，不对局域网开放
      .\start.ps1 -RtspPort 8554           # 554 被占时换个端口（这一次覆盖配置文件）
      .\start.ps1 -NoOnvif                 # 只推流，不做 ONVIF 设备模拟
      .\start.ps1 -Extra '--fps','60'      # 任何原样透传给 exe 的参数
      .\start.ps1 -Config "$env:ProgramData\Desk2ONVIF\config.json"
                                           # 安装版：用安装器写的那份配置

  **端口和监听地址以配置文件为准。** `-RtspPort` / `-HttpPort` / `-LocalOnly`
  只在真的传了的时候才覆盖配置文件 —— 不传就让 config.json 说了算，否则网页上
  改的端口每次启动都被这里的默认值改回去（issue #2）。

  这个脚本只做三件事：把路径拼对、把地址打出来、把进程跑起来。
  真正的参数解析在 exe 里（exe --help 是唯一的权威来源）。
#>
[CmdletBinding()]
param(
    [int]    $RtspPort = 554,
    [int]    $HttpPort = 8080,
    [switch] $LocalOnly,
    [switch] $NoSub,
    [switch] $NoOnvif,
    [string] $OnvifUser = 'admin',
    [string] $OnvifPassword = 'admin',
    # 原样透传给 exe 的额外参数，例如 -Extra '--fps','60'
    [string[]] $Extra = @(),
    # 绿色版模式：配置文件放在 exe 旁边，整个目录自包含、拷走就能用。
    # 不给这个开关时（安装版）用程序自己的默认位置
    # %APPDATA%\Desk2ONVIF\config.json —— 那是 Windows 上应用配置该在的地方，
    # 而且装在 Program Files 之类的只读目录时，往 exe 旁边写是要管理员权限的。
    [switch] $Portable,
    # 安装版：显式指定配置文件。给了它就不再走 -Portable / %APPDATA% 那两条
    # 分支 —— 安装包把配置写在 %ProgramData%\Desk2ONVIF\config.json，端口、
    # 监听地址和凭据都在里面，所以 start-installed.bat 走这条路。绿色版的
    # start.bat 不传它，行为不变。
    [string] $Config,
    # 认不出来的参数也照收 —— 这样 `start.bat --fps 60` 能直接用，
    # 而不必逼人写成 -Extra '--fps','60'。这些同样原样透传给 exe。
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]] $Rest
)

$ErrorActionPreference = 'Stop'

# --- 控制台统一 UTF-8 ------------------------------------------------------
# `start.bat` 里的 `chcp 65001` 解决的是 cmd 的代码页；直接跑 `start.ps1`
# 或者从别的宿主拉起时不一定有那一步。PowerShell 自己打印的中文/地址也要
# 按 UTF-8 输出，否则 exe 已经是 UTF-8 了，脚本标题和提示还是乱码。
# 没有控制台（例如计划任务）时 setter 可能抛异常，不能因此不启动。
try {
    $utf8 = New-Object System.Text.UTF8Encoding -ArgumentList $false
    [Console]::InputEncoding  = $utf8
    [Console]::OutputEncoding = $utf8
    $OutputEncoding            = $utf8
} catch {
    # 无控制台/宿主不支持时保持原样；exe 自己仍会 SetConsoleOutputCP。
}

# --- 路径全部相对脚本自己，和当前工作目录无关 -----------------------------
#
# 这一点是必需的，不是风格问题：exe 的 `--web-root` 默认值是**相对路径**
# `web/dist`，而"目录不存在"被**刻意**当成"没挂静态资源"而不是错误
#（见 src/main.cpp 里那段注释：Phase 5 之前根本没有 web/dist，而那时
# API 和 WS 就该能用）。所以从别的目录启动 exe 的话，界面会安静地不出现，
# 命令照跑、推流照推 —— 只有"网页打不开"这一个症状。
$root = $PSScriptRoot
$exe  = Join-Path $root 'desk2onvif.exe'
$web  = Join-Path $root 'web\dist'

if (-not (Test-Path -LiteralPath $exe)) {
    Write-Host "[x] 找不到 $exe" -ForegroundColor Red
    Write-Host "    这个脚本必须和 desk2onvif.exe 放在同一个目录里。"
    exit 1
}
if (-not (Test-Path -LiteralPath $web)) {
    Write-Host "[!] 找不到 $web —— 会起服务，但**网页界面打不开**。" -ForegroundColor Yellow
    Write-Host "    推流和 ONVIF 不受影响，只是 /api 之外的页面没有静态资源。"
}

# --- 组参数 ---------------------------------------------------------------
#
# `--console` 写在最前面：它不改变"跑什么"，改变的是"**谁在跑**"。加上它才有
# 单实例互斥体和日志文件这两样 ——
#   * 没有互斥体：快捷方式点两下 = 两个进程抢同一个 RTSP 端口，第二个绑不上，
#     用户看到的是"推流时不时连不上"，而不是任何一句能读懂的话。
#   * 没有日志文件：窗口一关，stderr 跟着消失，出过什么问题一点痕迹都不留。
# 这两样只属于长驻形态，所以显式声明，而不是让"传了 --rtsp 就算长驻"。
# --- 端口 / 监听地址：配置文件是权威，命令行只覆盖显式给出的那几项 --------
#
# 这一条对所有形态都成立（-Config 安装版、-Portable 绿色版、%APPDATA% 默认），
# 理由不是"安装版特殊"，而是**覆盖**本身的性质：exe 是命令行优先
# （`args.value("--http-port", cfg.web.port)`），命令行上一出现端口，配置文件里
# 的值就永远轮不到；而启动回写还会把覆盖后的值**写回**配置文件 —— 于是用户看到
# 的是"我在网页上改了端口、重启，它又回到 8080"。issue #2 报的就是这个，绿色版
# 复现得最明显（老版本 `-not $Config` 的判据只保护了安装版）。
#
# 所以：只有调用方**显式**给了 -RtspPort / -HttpPort / -LocalOnly 才追加。
# 判据用 $PSBoundParameters，理由同下面 ONVIF 凭据那段："没传"和"传了默认值"
# 必须分得开 —— 默认值躺在 param 块里不能算"传了"。
#
# `--http` / `--rtsp`（开不开服务）和端口是**两件事**，开关这半边保持原样：
#
#   · 绿色版 / %APPDATA% 位置：启动器的语义就是"把服务起起来"，两个开关照旧
#     无条件给（从 0.1.x 起就是这样，改了会让"双击启动却没网页"）。
#   · 安装版（-Config）：**不给**，让配置文件里的 `web.enabled` / `rtsp.enabled`
#     说了算。用户在网页上把 Web 关掉、存盘、再点 start-installed.bat，不该
#     被启动器强行打开 —— 那正是 main.cpp 里反复说的"一个关不掉的开关"。
#   · 显式传了 -RtspPort / -HttpPort 时，对应的开关一并给："我想用这个端口"
#     本身就意味着"这一次要开"。
#
# 变的是**端口**：只有显式传了才上命令行（issue #2）。
$overrideRtspPort = $PSBoundParameters.ContainsKey('RtspPort')
$overrideHttpPort = $PSBoundParameters.ContainsKey('HttpPort')

$argv = @('--console')
if (-not $Config -or $overrideRtspPort) { $argv += '--rtsp' }
if (-not $Config -or $overrideHttpPort) { $argv += '--http' }
if ($overrideRtspPort) { $argv += @('--rtsp-port', "$RtspPort") }
if ($overrideHttpPort) { $argv += @('--http-port', "$HttpPort") }
$argv += @('--web-root', $web)

if ($Config) {
    # 安装版：安装器写的配置在 ProgramData 里（Users 组可修改，网页保存配置
    # 才写得进去）。**显式路径**，不依赖 exe 的默认值 —— exe 的默认是
    # %APPDATA%，那是另一份，装完用它会读出一套全新的默认值。
    $cfg = $Config
    $argv += @('--config', $cfg)
    if (-not (Test-Path -LiteralPath $cfg)) {
        Write-Host "[!] $cfg 还不存在 —— 这次按内置默认值启动，保存时创建。" -ForegroundColor Yellow
    }
} elseif ($Portable) {
    # 绿色版：配置落在 exe 旁边，整个目录自包含，拷到别的机器也不打架。
    $cfg = Join-Path $root 'config.json'
    $argv += @('--config', $cfg)
    if (-not (Test-Path -LiteralPath $cfg)) {
        Write-Host '[i] 绿色版模式：还没有 config.json，这次用内置默认值，保存时创建。'
    }
} else {
    # 无 -Config / -Portable：用它自己的默认值 %APPDATA%\Desk2ONVIF\config.json。
    # 这样升级、卸载、重装都不会把配置弄丢，也不要求安装目录可写。
    $cfg = Join-Path $env:APPDATA 'Desk2ONVIF\config.json'
    if (-not (Test-Path -LiteralPath $cfg)) {
        Write-Host "[i] $cfg 还不存在，这次用内置默认值，保存时创建。"
    }
}
# 监听地址同理：只有显式给了 -LocalOnly 才追加 `--http-host`。以前绿色版这里
# 无条件传 0.0.0.0，于是用户在网页上选了"仅本机"、存盘、重启，服务又对局域网
# 敞开了 —— 而这和端口是**同一条断链**，只是后果更严重（端口错了连不上，监听
# 范围错了是别人能连上）。配置文件不存在时 exe 的默认值本来就是 0.0.0.0，
# 所以"首次运行不传"与旧行为完全一致。
if ($LocalOnly) {
    $argv += @('--http-host', '127.0.0.1')
}
if ($NoSub)     { $argv += '--no-sub' }

# --- ONVIF 凭据：**只在调用方显式给了的时候**才覆盖 ------------------------
#
# 这里原先是无条件追加 `--onvif-user admin --onvif-password admin`（上面两个
# 参数的默认值），于是配置文件里装机器时设好的那一对**每次启动都被踩掉**。
# 而 exe 那边是"命令行优先，没给才读配置"（main.cpp：args.value("--onvif-user",
# cfg.onvif.user)），所以命令行一给，"用户填的口令没生效"就必然发生 ——
# 这一条与安装包没写 web.user 是**两条独立的断链**，各自都能单独造成同一个症状。
#
# 判据用 $PSBoundParameters 而不是"值等不等于 admin"：后者分不出"用户就是要
# admin"和"没人传过"。**默认值此刻仍然写在上面的 param 块里**（-OnvifUser
# 的默认 'admin'），但它不再参与开火 —— 它只是"调用方真的传了这个参数"时
# 那个值的来源。
#
# **这条判据量过**（跑法、读数、结论都在 out\psbound\probe-results.txt）：
# 不给凭据参数时 ContainsKey 报 False，传了就报 True，`-File` 与同会话两种
# 跑法一致；默认值躺在 param 块里**不会**让它变成 True。这一条必须量，
# 因为整个修复就架在它上面 —— 判据若失效，这个改动不是"没生效"，
# 是**看起来生效了而其实什么都没发生**。
#
# 顺带量到一件事，免得后人以为这里的默认值还能兜住"显式传空口令"：
# `-OnvifUser ''` 在**同会话**调用下传得进去（given=True、值为空），
# 而 `-File` 这条路传不了 —— 空格分隔的空串被命令行 tokenizer 吃掉
# （报 MissingArgument），写成 `-OnvifUser=` 则整个 token 落进 $Rest、
# 参数根本没绑上、还被原样透传给 exe。而 start.bat / start-local.bat
# 走的正是 -File。所以"用空串把口令清掉"这件事只有同会话调用做得到，
# 这个脚本不依赖它（真要清口令，在控制台里改）。
$onvifUserGiven = $PSBoundParameters.ContainsKey('OnvifUser')
$onvifPassGiven = $PSBoundParameters.ContainsKey('OnvifPassword')

if ($NoOnvif) { $argv += '--no-onvif' } else {
    if ($onvifUserGiven) { $argv += @('--onvif-user',     $OnvifUser) }
    if ($onvifPassGiven) { $argv += @('--onvif-password', $OnvifPassword) }
}
if ($Extra.Count -gt 0) { $argv += $Extra }
if ($Rest.Count  -gt 0) { $argv += $Rest }

# --- 本机在局域网上的地址 -------------------------------------------------
#
# 用 UDP "connect" 让路由表挑一张网卡 —— **一个包都不会发出去**，
# 只是问内核"去这个地址你会走哪张网卡"。比枚举网卡再猜哪个是主用可靠。
function Get-LanAddress {
    try {
        $sock = New-Object Net.Sockets.UdpClient
        $sock.Connect('223.5.5.5', 53)
        $ip = ([Net.IPEndPoint]$sock.Client.LocalEndPoint).Address.ToString()
        $sock.Dispose()
        return $ip
    } catch {
        return $null
    }
}

$lan = Get-LanAddress

$subPath = if ($NoSub) { $null } else { 'live_sub' }

# --- 告示牌上要念**有效值**，不是出厂值，也不是覆盖值 ----------------------
#
# 上一版这里硬编码 "admin / admin"，而 :131 念的是那两个参数（覆盖值）。
# 于是"界面说 admin/admin、实际不是"可以一直存在而没有任何人发现 ——
# 用户照着屏幕上的账号去登录，登不进去，只能怪自己记错了。
# 有效值只有一个来源：**配置文件**（命令行给了的话以命令行为准，见上面那段）。
# 口令一律不打印：它在配置文件里是明文，但"把口令打在屏幕上"和"把口令打进日志"
# 只差一个截图。忘了口令就在控制台里改一个新的。
$effWebUser   = $null
$effOnvifUser = $null
$j = $null
$cfgKnown = Test-Path -LiteralPath $cfg
if ($cfgKnown) {
    try {
        $j = Get-Content -LiteralPath $cfg -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($j.web   -and $j.web.user)   { $effWebUser   = [string]$j.web.user }
        if ($j.onvif -and $j.onvif.user) { $effOnvifUser = [string]$j.onvif.user }
    } catch {
        Write-Host "[!] 读不了配置文件 $cfg（$($_.Exception.Message)）" -ForegroundColor Yellow
        Write-Host '    下面的登录名按**出厂值**显示，未必是程序实际用的那个。' -ForegroundColor Yellow
    }
}

# 端口和监听地址也念有效值。它们以配置文件为准（脚本没有显式覆盖的话），
# 这条对三种形态都成立 —— 上面 argv 那段已经让配置文件成为权威了，告示牌要是
# 还念脚本参数，屏幕上的地址和真正监听的就不是一回事。不这么做的话，装的时候
# 选了 8554/仅本机，告示牌上却印着 554/0.0.0.0 —— 用户照着念的地址去连，连不上，
# 而程序本身是对的。
$effRtspPort  = $RtspPort
$effHttpPort  = $HttpPort
$effLocalOnly = [bool]$LocalOnly
if ($cfgKnown -and $j) {
    if (-not $overrideRtspPort -and $j.rtsp -and $j.rtsp.port) {
        $effRtspPort = [int]$j.rtsp.port
    }
    if (-not $overrideHttpPort -and $j.web -and $j.web.port) {
        $effHttpPort = [int]$j.web.port
    }
    if (-not $LocalOnly -and $j.web -and $j.web.host) {
        $effLocalOnly = ([string]$j.web.host -eq '127.0.0.1')
    }
}
$hostForUrl = if ($effLocalOnly -or -not $lan) { '127.0.0.1' } else { $lan }
# 命令行显式给了 ONVIF 用户名就以它为准（与 exe 的优先级一致）。
$shownOnvifUser = if ($onvifUserGiven) { $OnvifUser } elseif ($effOnvifUser) { $effOnvifUser } else { 'admin' }
# Web 口令没有命令行覆盖（本脚本不传 --http-user/--http-password），所以 Web 那份看配置文件。

Write-Host ''
Write-Host '  Desk2ONVIF —— 桌面 → RTSP + ONVIF + Web 控制台' -ForegroundColor Cyan
Write-Host ('  ' + ('-' * 58))
Write-Host ("  主码流      rtsp://${hostForUrl}:${effRtspPort}/live")
if ($subPath) {
    Write-Host ("  子码流      rtsp://${hostForUrl}:${effRtspPort}/${subPath}   （给 NVR 多画面网格用）")
}
Write-Host ("  Web 控制台  http://${hostForUrl}:${effHttpPort}/")
if ($effWebUser) {
    Write-Host ("  Web 登录    ${effWebUser} / （口令不显示；忘了就在控制台里改一个新的）")
} else {
    Write-Host  ("  Web 登录    admin / admin   （出厂值；${cfg} 还不存在）")
}
if (-not $NoOnvif) {
    Write-Host ("  ONVIF       http://${hostForUrl}:${effHttpPort}/onvif/device_service")
    if ($effOnvifUser -or $onvifUserGiven) {
        Write-Host ("  NVR 凭据    用户名 ${shownOnvifUser}（口令不显示，和 Web 那份装完默认相同、之后各自独立）")
    } elseif ($cfgKnown) {
        Write-Host  ("  NVR 凭据    用户名 ${shownOnvifUser}（配置里没写 onvif.user，用的是默认值）")
    } else {
        Write-Host  ("  NVR 凭据    用户名 ${shownOnvifUser} / 口令 admin   （出厂值；还没有 config.json）")
    }
}
Write-Host ('  ' + ('-' * 58))

if (-not $effLocalOnly) {
    Write-Host '  [!] Web 控制台要登录，但出厂口令 admin/admin 是公开的，' -ForegroundColor Yellow
    Write-Host '      而这里监听的是 0.0.0.0 —— 在改掉口令之前，局域网内任何机器' -ForegroundColor Yellow
    Write-Host '      都能进来看你的桌面画面、读配置、改配置。' -ForegroundColor Yellow
    Write-Host '      改口令：控制台 → 配置 → 登录用户名/登录口令（存完当场生效，不用重启）。' -ForegroundColor Yellow
    Write-Host '      只想本机用：改用 start-local.bat。' -ForegroundColor Yellow
    Write-Host ''
}

Write-Host '  Ctrl+C 停止。' -ForegroundColor DarkGray
Write-Host ''

# --- 跑 -------------------------------------------------------------------
# 前台运行，不用 Start-Process：Ctrl+C 要能直接递到 exe（它自己处理
# 优雅停机：发 Bye、关 RTSP、收尾写文件）。Start-Process 会把它挡在外面。
& $exe @argv
$code = $LASTEXITCODE
Write-Host ''
if ($code -eq 0) {
    Write-Host '  已正常退出。' -ForegroundColor Green
} else {
    Write-Host "  退出码 $code" -ForegroundColor Red
    Write-Host '  常见原因：554/8080/3702 被占用（换个端口试试），或没有可录的显示输出。'
}
exit $code
