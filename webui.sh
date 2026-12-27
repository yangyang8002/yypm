#!/system/bin/sh
# =========================================================
# yypm WebUI 后端 —— 由 webroot/index.html 通过 ksu.exec 调用
#
# 用法:
#   webui.sh fetch       手动获取并挂载 keybox
#   webui.sh auto <on|off> 切换自动获取
#   webui.sh status      输出状态(key=value)
#   webui.sh mount       把缓存的 keybox 挂载到 tricky_store
#   webui.sh check-packages  检查附属模块（TEESimulator / PIF 等）是否有更新
#   webui.sh update      检查模块自身是否有新版本（默认自建服务器 update.json，GitHub 兜底）
#   webui.sh download-self <url>  下载新版模块包到 /data/adb/yypm/update.zip
#   webui.sh install-self        把已下载的 update.zip 交给 ksud 自动安装
#   webui.sh update-self <url>   下载 + 校验版本 + 自动安装（WebUI 一键更新用）
# =========================================================
MODDIR="$(cd "$(dirname "$0")" && pwd)"
. "$MODDIR/common.sh"

# 下载新版模块包（先自建服务器，再退回传入的 GitHub 地址），成功返回 0
download_self() { # $1 = 备用 url
    [ -n "${1:-}" ] || { echo "DOWNLOAD=FAIL(no url)"; return 1; }
    mkdir -p "$DATA_DIR"
    for u in "$(api_url module)" "$1"; do
        [ -n "$u" ] || continue
        rm -f "$DATA_DIR/update.zip"
        if download_retry "$u" "$DATA_DIR/update.zip"; then
            echo "DOWNLOAD=OK"
            echo "SOURCE=$u"
            echo "SAVED=$DATA_DIR/update.zip"
            echo "SIZE=$(wc -c < "$DATA_DIR/update.zip" 2>/dev/null | tr -d ' ')"
            return 0
        fi
        echo "源失败，尝试下一个: $u"
    done
    rm -f "$DATA_DIR/update.zip"
    echo "DOWNLOAD=FAIL"
    return 1
}

# 把已装到暂存区的模块文件同步到生效目录，让更新立刻可用（不必等重启）。
# KernelSU 的 ksud install 只写 modules_update，重启时才接管；这里补上
# "立即生效"这一步，否则用户更新完会发现版本号变了、界面却还是旧的。
# 注意用独立副本（不用 cp -a 硬链接），避免覆盖源文件时连带污染。
sync_live() {
    S=/data/adb/modules_update/yypm
    L=/data/adb/modules/yypm
    [ -d "$S" ] || return 0
    mkdir -p "$L" "$L/webroot" 2>/dev/null
    # 用「排除法」而不是白名单。白名单每次加新文件都会漏：v2.3.2 加了 appinfo.dex，
    # 这里没跟着加，结果应用内更新完 dex 一直不在生效目录，应用名/图标始终出不来，
    # 直到重启才被 KernelSU 接管。改成"除了安装期文件，其余全同步"。
    local f base
    for f in "$S"/*; do
        [ -f "$f" ] || continue
        base="${f##*/}"
        case "$base" in
            customize.sh|update|remove|uninstall.sh|disable) continue ;;
        esac
        cat "$f" > "$L/$base" 2>/dev/null
    done
    if [ -d "$S/webroot" ]; then
        for f in "$S/webroot"/*; do
            [ -f "$f" ] || continue
            cat "$f" > "$L/webroot/${f##*/}" 2>/dev/null
        done
    fi
    chmod 755 "$L"/*.sh "$L/verify_tool" 2>/dev/null
    chmod 644 "$L"/*.dex "$L/module.prop" "$L/pubkey.b64" "$L/pubkey.fp" "$L/webroot"/*.html 2>/dev/null
    rm -f "$L/update" 2>/dev/null
    return 0
}

# 用 ksud 把 update.zip 装进 modules_update（重启后生效）
install_self() {
    KS=$(ksud_bin)
    Z="$DATA_DIR/update.zip"
    [ -s "$Z" ] || { echo "INSTALL=FAIL(没有已下载的包)"; return 1; }
    # 版本防回退：包内 versionCode 不高于当前就丢弃，避免误降级
    pkg_vc=$(zip_version "$Z" 2>/dev/null)
    cur_vc=$(vc_of "$MODDIR")
    if [ -n "$pkg_vc" ] && [ -n "$cur_vc" ] && [ "$pkg_vc" -le "$cur_vc" ] 2>/dev/null; then
        echo "INSTALL=SKIP"
        echo "PKG_VCODE=$pkg_vc"
        echo "CUR_VCODE=$cur_vc"
        rm -f "$Z"
        return 0
    fi
    # Ed25519 验签：拉 manifest 拿 module.signature，验不过拒绝安装。
    # 签名缺失（旧服务端）才降级为仅版本号校验。
    download_retry "$(api_url manifest)" "$TMP/manifest.json" >/dev/null 2>&1
    msig=$(manifest_module_field signature)
    if [ -n "$msig" ]; then
        if verify_blob_sig "$Z" "$msig"; then
            echo "VERIFY=OK"
        else
            echo "INSTALL=FAIL(验签失败，包可能被篡改)"
            rm -f "$Z"
            return 1
        fi
    else
        echo "VERIFY=SKIP(服务端无签名字段)"
    fi
    [ -n "$KS" ] || { echo "INSTALL=FAIL(未找到 ksud)"; echo "SAVED=$Z"; return 1; }
    lsout=$("$KS" module install "$Z" 2>&1)
    rc=$?
    echo "$lsout"
    if [ "$rc" -ne 0 ]; then
        echo "INSTALL=FAIL"
        echo "SAVED=$Z"
        return 1
    fi
    rm -f "$Z"
    echo "INSTALL=OK"
    echo "PKG_VCODE=${pkg_vc:-?}"
    echo "CUR_VCODE=${cur_vc:-?}"
    # 同步到生效目录，让新版本立刻可用
    if sync_live; then
        echo "LIVE=SYNCED"
    else
        echo "LIVE=SYNC_FAIL"
    fi
    return 0
}

# ---- 异步任务（v2.8.12）----
# 为什么需要：WebUI 的 ksu.exec 有 20 秒硬超时，而「检查附属模块」「一键安装」「一键更新」
# 要下几 MB 包、跑 ksud 安装，动辄几十秒到几分钟 —— 期间页面点不动、按钮永远停在
# 「检查中」，用户只能杀进程重开。改成：发起动作立刻返回（真正干活的是后台进程），
# 前端每秒轮询进度，页面全程可操作。
# 状态文件：$DATA_DIR/jobs/<name>.{log,rc,pid}
#   log = 动作完整输出；rc = 退出码（存在即已结束）；pid = 后台进程号
job_name_ok() { case "${1:-}" in ''|*[!A-Za-z0-9_.-]*) return 1 ;; esac; return 0; }

job_start() { # $1=任务名  $2..=要执行的 webui.sh 动作（如 check-packages）
    local name="${1:-}"; shift 2>/dev/null || true
    # $0 必须在此时取：runner 里的 $0 是 runner 自己，不是 webui.sh。
    # 再把它转成绝对路径 —— 万一调用方用的是相对路径（./webui.sh），
    # runner 换了工作目录后就找不到脚本了。
    local self="$0"
    case "$self" in
        /*) ;;
        *) self="$(cd "$(dirname "$self")" 2>/dev/null && pwd)/$(basename "$self")" ;;
    esac
    job_name_ok "$name" || { echo "JOB=FAIL(bad name)"; return 1; }
    [ "$#" -ge 1 ] || { echo "JOB=FAIL(no action)"; return 1; }
    local d="$DATA_DIR/jobs"
    mkdir -p "$d" 2>/dev/null || { echo "JOB=FAIL(no dir)"; return 1; }
    rm -f "$d/$name.rc" "$d/$name.pid" 2>/dev/null
    : > "$d/$name.log" 2>/dev/null
    # 生成 runner：参数逐个单引号包裹（单引号串能挡住 $ 与反引号的二次展开，
    # 所以唯一要拒的就是参数里本身带单引号；动作名/URL/base64 都不会有）
    local runner="$d/$name.runner.sh" a bad=0
    {
        echo '#!/system/bin/sh'
        printf 'exec '
        printf "'%s' " "$self"
        for a in "$@"; do
            case "$a" in
                *"'"*) bad=1; break ;;
            esac
            printf "'%s' " "$a"
        done
        printf '>> %s 2>&1\n' "'$d/$name.log'"
    } > "$runner" 2>/dev/null
    if [ "$bad" = "1" ]; then echo "JOB=FAIL(unsafe arg)"; return 1; fi
    chmod 755 "$runner" 2>/dev/null
    # nohup：忽略 SIGHUP，su -c 退出后后台进程继续跑（不放进子壳，$! 才是真正的进程号）
    # 外层子壳负责写 rc：runner 里是 exec，进程退出后不会再执行下面的命令
    nohup sh -c "sh '$runner'; echo \$? > '$d/$name.rc'" >/dev/null 2>&1 &
    echo $! > "$d/$name.pid" 2>/dev/null
    echo "JOB=$name"
    echo "STATE=started"
    return 0
}

job_poll() { # $1=任务名  $2=前端已读行数
    local name="${1:-}" from="${2:-0}"
    job_name_ok "$name" || { echo "STATE=bad"; return 1; }
    case "$from" in ''|*[!0-9]*) from=0 ;; esac
    # 注意：local 同一条语句里后面的变量取不到前面刚赋的值（$d 会是空），必须分开写
    local d="$DATA_DIR/jobs"
    local log="$d/$name.log" rc="$d/$name.rc" pid=""
    [ -f "$d/$name.pid" ] && pid=$(cat "$d/$name.pid" 2>/dev/null)
    local total=0
    [ -f "$log" ] && total=$(wc -l < "$log" 2>/dev/null | tr -d ' ')
    total=${total:-0}
    if [ -f "$rc" ]; then
        local code
        code=$(cat "$rc" 2>/dev/null)
        case "$code" in ''|*[!0-9]*) code="?" ;; esac
        if [ "$code" = "0" ]; then echo "STATE=done"; else echo "STATE=failed"; fi
        echo "RC=$code"
    elif [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        echo "STATE=running"
    else
        # 进程没了又没写 rc：被系统杀了或异常退出
        echo "STATE=failed"
        echo "RC=?"
    fi
    echo "TOTAL=$total"
    if [ "$total" -gt "$from" ] 2>/dev/null; then
        tail -n "+$((from + 1))" "$log" 2>/dev/null | sed 's/^/L|/'
    fi
    return 0
}

job_clean() { # 清掉某任务的文件（防 jobs 目录无限长）
    local name="${1:-}"
    job_name_ok "$name" || return 1
    local d="$DATA_DIR/jobs"
    rm -f "$d/$name.log" "$d/$name.rc" "$d/$name.pid" "$d/$name.runner.sh" 2>/dev/null
    return 0
}

# 反挂锁定闸门：除反挂自身的动作外，一律拒绝执行。
# 白名单里这几个是排查/解锁必需的，锁定后必须仍然可用，否则没法恢复。
case "${1:-status}" in
    anti-cheat-*|log|log-clear|cfg-export|job-start|job-poll|job-clean) ;;
    *)
        if ac_guard; then :; else
            echo "AC_LOCKED=1"
            echo "AC_LOCK_REASON=$(ac_lock_reason)"
            echo "AC_LOCK_SINCE=$(sed -n 's/^since=//p' "$AC_LOCK" 2>/dev/null | head -1)"
            exit 1
        fi
        ;;
esac

case "${1:-status}" in
    job-start)
        # 注意：这里绝不能用「位置参数切片」写法（美元符 + 花括号 + @ + 冒号 + 数字）——
        # 那是 bash/ksh93 专属语法，Android 的 mksh 解析这条 case 语句时直接报
        # bad substitution，导致【所有】动作一起失败（v2.8.12 事故根因）。
        # POSIX 做法：先 shift 掉子命令名，再 "$@"。
        shift
        job_start "$@"
        ;;
    job-poll)
        job_poll "${2:-}" "${3:-0}"
        ;;
    job-clean)
        job_clean "${2:-}"
        echo "JOB_CLEAN=OK"
        ;;
    fetch)
        echo "正在获取 keybox ..."
        # 走带有效性判断与回滚的安全流程（手动操作，不受"仅 WiFi"约束）
        if fetch_keybox_safe; then
            echo "KEYBOX=OK"
        else
            echo "KEYBOX=FAIL"
        fi
        echo "---STATUS-BEGIN---"
        echo_status
        echo "---STATUS-END---"
        ;;
    device-keybox)
        # v2.8.20：keybox 的第二来源 —— 本机 KeyMint TA 向 Google RKP 申请「本机专属」keybox
        # （Duck ToolBox 的 Device RKP Issuer）。成功后 keybox_source=device，后续周期不再
        # 拉服务端 keybox（fetch_keybox_safe 走 device 分支）。
        echo "[·] 调用 Duck ToolBox Device RKP Issuer（V2 失败自动回退 AIDL V1，约 10-30 秒）..."
        cfg_set keybox_source device
        if device_keybox_issue; then
            device_keybox_install
            echo "KEYBOX=OK"
        else
            echo "KEYBOX=FAIL"
            tail -n 4 "$LOG" 2>/dev/null
        fi
        echo "---STATUS-BEGIN---"
        echo_status
        echo "---STATUS-END---"
        ;;
    keybox-source)
        case "${2:-}" in
            remote|device) cfg_set keybox_source "$2"; echo "KEYBOX_SOURCE=$2" ;;
            *) echo "用法: keybox-source remote|device"; exit 1 ;;
        esac
        ;;
    auto)
        [ "$2" = "on" ] || [ "$2" = "off" ] || { echo "用法: auto on|off"; exit 1; }
        set_auto "$2"
        echo "AUTO_FETCH=$2"
        ;;
    bl)
        if hide_bl; then echo "BL=OK"; else echo "BL=FAIL"; fi
        echo_status | grep -E 'BL_HIDDEN'
        ;;
    auto-bl)
        [ "$2" = "on" ] || [ "$2" = "off" ] || { echo "用法: auto-bl on|off"; exit 1; }
        cfg_set auto_bl "$2"
        echo "AUTO_BL=$2"
        ;;
    debug)
        if close_debug; then echo "DEBUG=OK"; else echo "DEBUG=FAIL"; fi
        echo_status | grep -E 'DEBUG_CLOSED'
        ;;
    auto-debug)
        [ "$2" = "on" ] || [ "$2" = "off" ] || { echo "用法: auto-debug on|off"; exit 1; }
        cfg_set auto_debug "$2"
        echo "AUTO_DEBUG=$2"
        ;;
    mount)
        mkdir -p "$TRICKY_DIR"
        if [ -f "$KEYBOX_CACHE" ]; then
            cp "$KEYBOX_CACHE" "$KEYBOX_DEST"
            chmod 644 "$KEYBOX_DEST"
            echo "MOUNT=OK"
            echo "KEYBOX_SIZE=$(wc -c < "$KEYBOX_DEST" 2>/dev/null | tr -d ' ')"
            ensure_security_patch
        elif [ -f "$KEYBOX_DEST" ]; then
            echo "MOUNT=OK(already)"
            echo "KEYBOX_SIZE=$(wc -c < "$KEYBOX_DEST" 2>/dev/null | tr -d ' ')"
            ensure_security_patch
        else
            echo "MOUNT=FAIL(no keybox cached)"
        fi
        ;;
    daily-check)
        # v2.8.11：手动触发每日检查（force 绕过 24h 门闸；只查不装）
        echo "正在执行每日更新检查 ..."
        daily_check force
        echo "DAILY_CHECK_AT=$(sed -n 's/^at=//p' "$DATA_DIR/daily_check.prop" 2>/dev/null | head -1)"
        echo "DAILY_CHECK_RESULT=$(sed -n 's/^result=//p' "$DATA_DIR/daily_check.prop" 2>/dev/null | head -1)"
        echo "DAILY_CHECK_PKGS=$(sed -n 's/^pkgs=//p' "$DATA_DIR/daily_check.prop" 2>/dev/null | head -1)"
        echo "DAILY_CHECK_SELF=$(sed -n 's/^self=//p' "$DATA_DIR/daily_check.prop" 2>/dev/null | head -1)"
        echo "UPDATE_NEED=$(update_state_field need 0)"
        echo "UPDATE_SUMMARY=$(update_state_field summary -)"
        ;;
    daily-check-auto)
        case "${2:-}" in on|off) cfg_set daily_check "$2" ;; *) echo "用法: daily-check-auto on|off"; exit 1 ;; esac
        log "[·] 每日更新检查已设为 ${2}"
        echo "DAILY_CHECK_ENABLE=$2"
        ;;
    check-packages)
        echo "正在检查附属模块更新 ..."
        check_updates
        # 结构化结果放最后：每行 6 段 NC|文件名|模块id|本地版本|云端版本|说明
        # （NC = OK/UPD/NEW/MISMATCH/ERR），WebUI 按段数解析
        if [ -f "$TMP/check_out.txt" ]; then
            while IFS='|' read -r tag fn mid lvc rvc st msg; do
                echo "$st|$fn|$mid|$lvc|$rvc|$msg"
            done < "$TMP/check_out.txt"
        fi
        echo "UPDATE_CHECKED=$(update_state_field checked_at 未检查)"
        echo "UPDATE_NEED=$(update_state_field need 0)"
        echo "UPDATE_SUMMARY=$(update_state_field summary -)"
        echo "UPDATE_STATE=$(update_state_field state -)"
        echo "UPDATE_TOTAL=$(wc -l < "$TMP/check_out.txt" 2>/dev/null | tr -d ' ')"
        ;;
    update)
        # 默认源 = 自建服务器（update.json）；GitHub API 兜底（v2.8.14）
        check_module_release
        ;;
    download-self)
        # 供 WebUI 调用：先试自建服务器（实测最稳），再退回传入的 GitHub 地址。
        # 设备上不一定有 curl，网页端直接调 curl 会失败。
        download_self "${2:-}" || exit 1
        ;;
    install-self)
        install_self
        ;;
    update-self)
        # 一键更新：下载 -> 版本防回退 -> ksud 自动安装，装完提示重启
        echo "正在下载新版本 ..."
        download_self "${2:-}" || exit 1
        echo "正在自动安装 ..."
        install_self
        ;;
    install-all)
        # 一键安装：把检查到的可更新附属模块批量交给 ksud（重启后生效）
        # 失败也要把完整输出刷新到 job 日志（v2.8.16）：原先 install_all_packages 返回非 0 时
        # 后面两条命令可能被 && 串联吞掉，WebUI 只看到空输出，像「点了没反应」。
        install_all_packages
        _ia_rc=$?
        echo "INSTALL_ALL_RC=$_ia_rc"
        # 装完顺手把 HMA-OSS 的默认隐藏配置写好（首启即生效）+ 清退被替代的旧组件
        hma_oss_autocfg || true
        cleanup_replaced_mods || true
        exit $_ia_rc
        ;;
    log)
        # 显示日志尾部（默认 120 行）
        N="${2:-120}"
        case "$N" in ''|*[!0-9]*) N=120 ;; esac
        [ "$N" -gt 500 ] 2>/dev/null && N=500
        if [ -f "$LOG" ]; then
            echo "LOG_LINES=$(wc -l < "$LOG" 2>/dev/null | tr -d ' ')"
            echo "LOG_SIZE=$(wc -c < "$LOG" 2>/dev/null | tr -d ' ')"
            echo "---LOG-BEGIN---"
            tail -n "$N" "$LOG"
            echo "---LOG-END---"
        else
            echo "LOG_LINES=0"
            echo "LOG_SIZE=0"
            echo "---LOG-BEGIN---"
            echo "(暂无日志)"
            echo "---LOG-END---"
        fi
        ;;
    log-clear)
        : > "$LOG" 2>/dev/null
        log "[·] 日志已由 WebUI 清空"
        echo "LOG_CLEAR=OK"
        ;;
    cfg-export)
        # 导出配置：把 config.prop 里的键值对直接输出，WebUI 可复制保存
        echo "---CFG-BEGIN---"
        if [ -f "$CONFIG" ]; then
            grep -v '^[[:space:]]*$' "$CONFIG" 2>/dev/null | grep -v '^#'
        fi
        echo "---CFG-END---"
        ;;
    cfg-import)
        # 导入配置：参数是 base64 编码的键值文本（避免引号/空格被 shell 吃掉）
        [ -n "${2:-}" ] || { echo "CFG_IMPORT=FAIL(无内容)"; exit 1; }
        mkdir -p "$DATA_DIR" 2>/dev/null
        if ! echo "$2" | base64 -d > "$TMP/cfg_in.txt" 2>/dev/null || [ ! -s "$TMP/cfg_in.txt" ]; then
            echo "CFG_IMPORT=FAIL(base64 解码失败)"
            exit 1
        fi
        # 只接受白名单键，值里不放换行，避免写坏配置文件
        : > "$TMP/cfg_clean.txt"
        while IFS= read -r line; do
            local k=${line%%=*} v=${line#*=}
            case "$k" in
                auto_fetch|auto_bl|auto_debug|check_interval|pubkey_use|wifi_only|hide_apps_enable|hide_apps|deep_bl|abnormal_paths|anti_cheat|anti_cheat_ids|security_patch|abnormal_auto|risk_autohide|auto_target|mirror_urls|mirror_url_list|mirror_nodes|mirror_speed_test|mirror_test_ttl|hma_auto|hma_scope|susfs_harden|daily_check|wallet_fix|keybox_source|debug)
                    [ "$line" = "$k" ] && continue      # 没有 = 的裸键跳过
                    printf '%s=%s\n' "$k" "$v" >> "$TMP/cfg_clean.txt"
                    ;;
            esac
        done < "$TMP/cfg_in.txt"
        if [ ! -s "$TMP/cfg_clean.txt" ]; then
            echo "CFG_IMPORT=FAIL(没有可导入的配置项)"
            exit 1
        fi
        cp -f "$TMP/cfg_clean.txt" "$CONFIG"
        chmod 600 "$CONFIG" 2>/dev/null
        log "[✓] 配置已从 WebUI 导入（$(wc -l < "$TMP/cfg_clean.txt" | tr -d ' ') 项）"
        echo "CFG_IMPORT=OK"
        echo "CFG_ITEMS=$(wc -l < "$TMP/cfg_clean.txt" 2>/dev/null | tr -d ' ')"
        echo "---CFG-BEGIN---"
        grep -v '^[[:space:]]*$' "$CONFIG" 2>/dev/null
        echo "---CFG-END---"
        ;;
    set-interval)
        # 设置检查间隔（秒）
        H="${2:-}"
        case "$H" in
            1) S=3600 ;;
            6) S=21600 ;;
            12) S=43200 ;;
            24) S=86400 ;;
            *) echo "用法: set-interval 1|6|12|24（小时）"; exit 1 ;;
        esac
        cfg_set check_interval "$S"
        log "[·] 检查间隔已设为 ${H} 小时"
        echo "CHECK_INTERVAL=$S"
        echo "CHECK_INTERVAL_H=$H"
        ;;
    health)
        echo "正在检测下载源连通性 ..."
        health_check | while IFS='|' read -r n c ms hp; do
            echo "HEALTH|$n|$c|$ms|${hp:-0}"
        done
        echo "HEALTH_DONE=1"
        ;;
    pubkey)
        echo "PUBKEY_FP=$(pubkey_fp)"
        echo "PUBKEY_EXPECT=$(expect_pubkey_fp)"
        echo "PUBKEY_INTACT=$(pubkey_intact)"
        echo "PUBKEY_ACTIVE=$(basename "$(active_pubkey)")"
        ;;
    wifi-only)
        [ "$2" = "on" ] || [ "$2" = "off" ] || { echo "用法: wifi-only on|off"; exit 1; }
        cfg_set wifi_only "$2"
        echo "WIFI_ONLY=$2"
        ;;
    debug-log)
        [ "$2" = "on" ] || [ "$2" = "off" ] || { echo "用法: debug-log on|off"; exit 1; }
        cfg_set debug "$2"
        echo "DEBUG=$2"
        [ "$2" = "on" ] && log "[·] 调试日志已开启（webui）"
        ;;
    diag)
        export_diag
        ;;
    rollback)
        echo "正在从本地池回滚 ..."
        if rollback_keybox; then
            echo "ROLLBACK=OK"
            echo "KEYBOX_SHA256=$(sha256_of "$KEYBOX_DEST")"
        else
            echo "ROLLBACK=FAIL(本地池没有可用的 keybox)"
        fi
        ;;
    pool)
        # 本地已验签 keybox 池
        N=0
        if [ -d "$CACHE_DIR" ]; then
            for f in $(ls -1t "$CACHE_DIR"/*.xml 2>/dev/null); do
                [ -s "$f" ] || continue
                N=$((N + 1))
                TS=$(cat "$CACHE_DIR/$(basename "$f" .xml).ts" 2>/dev/null)
                [ -n "$TS" ] && WHEN=$(date -d "@$TS" '+%m-%d %H:%M' 2>/dev/null) || WHEN="-"
                CUR=""
                [ "$(basename "$f" .xml)" = "$(sha256_of "$KEYBOX_DEST")" ] && CUR=" [当前使用]"
                echo "POOL|$(basename "$f" .xml)|$WHEN|$(wc -c < "$f" | tr -d ' ')$CUR"
            done
        fi
        echo "POOL_COUNT=$N"
        ;;
    server)
        # 服务端状态（来自最近一次拉取的 manifest）
        echo "SERVER_VALIDITY=$(remote_validity_level)"
        echo "SERVER_DAYS=$(remote_days_remaining)"
        echo "SERVER_REASON=$(remote_validity_reason)"
        echo "SERVER_FALLBACKS=$(remote_fallback_count)"
        echo "SERVER_KEYBOX_SHA=$(remote_keybox_sha)"
        [ -f "$TMP/manifest.json" ] && echo "SERVER_UPDATED=$(json_get "$TMP/manifest.json" updated_at)"
        ;;
    net)
        echo "NET_WIFI=$(net_is_wifi)"
        echo "WIFI_ONLY=$(cfg_get wifi_only off)"
        ;;
    security-patch)
        # 安全补丁级别对齐：先尽力生成/对齐为 prop 模式，再报告前后内容。
        # 外来文件（Pass.sh / TrickyStore 自带 / 用户手写）备份 .bak 后覆盖。
        sp_before_state=$(security_patch_state)
        sp_before=""
        [ -f "$SP_FILE" ] && sp_before=$(cat "$SP_FILE" 2>/dev/null)
        ensure_security_patch
        echo "SP_STATE_BEFORE=$sp_before_state"
        echo "SP_STATE=$(security_patch_state)"
        echo "SP_PATH=$SP_FILE"
        echo "SP_PROP=$(getprop ro.build.version.security_patch 2>/dev/null | tr -d ' \r')"
        echo "SP_CFG=$(cfg_get security_patch auto)"
        [ -f "$SP_FILE.bak" ] && echo "SP_BAK=1"
        if [ -n "$sp_before" ]; then
            echo "---SP-BEFORE-BEGIN---"
            printf '%s\n' "$sp_before"
            echo "---SP-BEFORE-END---"
        fi
        if [ -f "$SP_FILE" ]; then
            echo "---SP-AFTER-BEGIN---"
            cat "$SP_FILE"
            echo "---SP-AFTER-END---"
        fi
        ;;

    # ---- 环境对抗 ----
    hide-apps)
        # 列出当前隐藏应用列表与执行状态
        echo "HIDE_APPS_ENABLE=$(cfg_get hide_apps_enable off)"
        echo "HIDE_APPS_LIST=$(cfg_get hide_apps '')"
        echo "HIDE_APPS_COUNT=$(hide_apps_list | wc -l | tr -d ' ')"
        echo "HIDE_APPS_APPLIED=$(hide_apps_applied)"
        echo "PM_BIN=$(pm_bin 2>/dev/null || echo none)"
        ;;
    hide-apps-set)
        # 参数是 base64 编码的包名列表（换行/空格/逗号都可能出现）
        [ -n "${2:-}" ] || { echo "HIDE_APPS_SET=FAIL(无内容)"; exit 1; }
        mkdir -p "$TMP" 2>/dev/null
        if ! echo "$2" | base64 -d > "$TMP/hide_apps_in.txt" 2>/dev/null; then
            echo "HIDE_APPS_SET=FAIL(base64 解码失败)"
            exit 1
        fi
        V=$(hide_apps_normalize < "$TMP/hide_apps_in.txt" | tr '\n' ' ')
        V=${V% }   # 去掉 tr 留下的结尾空格
        cfg_set hide_apps "$V"
        log "[·] 隐藏应用名单已更新（$(printf '%s' "$V" | wc -w | tr -d ' ') 个）"
        # v2.8.7 自动化：写完立即同步进 HMA-OSS 配置（查询级隐藏），无需再手动「应用」
        hide_apps_sync
        echo "HIDE_APPS_SET=OK"
        echo "HIDE_APPS_COUNT=$(hide_apps_list | wc -l | tr -d ' ')"
        ;;
    hide-apps-auto)
        case "${2:-}" in on|off) cfg_set hide_apps_enable "$2" ;; *) echo "用法: hide-apps-auto on|off"; exit 1 ;; esac
        # v2.8.7 自动化：开关一翻立即同步配置；残留清除由 service.sh 开机迁移自动做
        hide_apps_sync
        log "[·] 隐藏名单自动同步已设为 ${2}（查询级隐藏，经 HMA-OSS 生效）"
        echo "HIDE_APPS_ENABLE=$2"
        ;;
    hma-cfg)
        # 手动触发：HMA-OSS 自动配置 + 旧组件清退 + SUSFS 加固，并回报最新状态。
        # v2.8.8：手动按钮走 force —— 不受 hma_auto 开关拦截（开关只管自动路径）。
        hma_oss_autocfg force
        cleanup_replaced_mods >/dev/null 2>&1
        susfs_harden >/dev/null 2>&1
        echo "HMA_CFG=$(hma_cfg_state)"
        echo "HMA_APPS=$(hma_hidden_apps 2>/dev/null | grep -c . | tr -d ' ')"
        echo "HMA_SCOPE=$(hma_scope_list | tr '\n' ' ' | sed 's/^ *//; s/ *$//')"
        echo "KSU_PKG=$(ksu_manager_pkg 2>/dev/null || echo none)"
        echo "SUSFS_TOOL=$(susfs_tool >/dev/null 2>&1 && echo ready || echo none)"
        ;;
    hma-mgr)
        # 打开 HMA-OSS 管理器（查看/修改自动写入的配置；monkey 拉 LAUNCHER 不用管 activity 名）
        if pm path "$HMA_MGR_PKG" >/dev/null 2>&1; then
            monkey --pct-syskeys 0 -p "$HMA_MGR_PKG" 1 >/dev/null 2>&1
            echo "HMA_MGR=ok"
        else
            echo "HMA_MGR=missing"
        fi
        ;;
    fusefixer-setup)
        # P1-⑨：直写 LSPosed modules_config.db —— 启用 FuseFixer 并把系统框架加入作用域。
        # v2.8.8：逻辑收进 common.sh 的 fusefixer_lspd_setup（开机自动 ff_lspd_auto 与此共用）。
        if fusefixer_lspd_setup; then
            echo "LSPD=OK"
        else
            echo "LSPD=FAIL(未检测到 LSPosed 或写入失败：先在「附属模块」装 LSPosed 再试)"
        fi
        ;;

    deep-bl)
        hide_bl_deep
        echo "DEEP_BL_RESULT=$?"
        echo "MOUNT_HIDER=$(mount_hider_present 2>/dev/null || echo none)"
        ;;
    deep-bl-auto)
        case "${2:-}" in on|off) cfg_set deep_bl "$2" ;; *) echo "用法: deep-bl-auto on|off"; exit 1 ;; esac
        log "[·] 自动深度伪装已设为 ${2}"
        echo "DEEP_BL=$2"
        ;;
    # ---- v2.8.8 对抗自动化逐项开关：开 = 开机/巡检自动执行 + 切换即生效；关 = 只留手动按钮 ----
    sp-auto)
        case "${2:-}" in on|off) cfg_set security_patch "$2" ;; *) echo "用法: sp-auto on|off"; exit 1 ;; esac
        log "[·] 安全补丁自动对齐已设为 ${2}"
        [ "${2:-}" = "on" ] && ensure_security_patch >/dev/null 2>&1
        echo "SECURITY_PATCH=$2"
        ;;
    risk-auto)
        case "${2:-}" in on|off) cfg_set risk_autohide "$2" ;; *) echo "用法: risk-auto on|off"; exit 1 ;; esac
        log "[·] 风险应用自动隐藏已设为 ${2}"
        [ "${2:-}" = "on" ] && { risk_apps_autohide; hide_apps_sync; }
        echo "RISK_AUTOHIDE=$2"
        ;;
    abnormal-auto)
        case "${2:-}" in on|off) cfg_set abnormal_auto "$2" ;; *) echo "用法: abnormal-auto on|off"; exit 1 ;; esac
        log "[·] 异常痕迹自动清理已设为 ${2}"
        [ "${2:-}" = "on" ] && clean_abnormal >/dev/null 2>&1
        echo "ABNORMAL_AUTO=$2"
        ;;
    hma-auto)
        case "${2:-}" in on|off) cfg_set hma_auto "$2" ;; *) echo "用法: hma-auto on|off"; exit 1 ;; esac
        log "[·] HMA 查询级隐藏自动配置已设为 ${2}"
        [ "${2:-}" = "on" ] && hma_oss_autocfg force
        echo "HMA_AUTO=$2"
        ;;
    wallet-fix-auto)
        # v2.8.18 Google Wallet 过检开关（默认 on）。开/关都会立刻重写 HMA 作用域 +
        # TEESimulator 目标清单；PIF 由服务端 auto 标记的自动安装/更新负责。
        case "${2:-}" in on|off) cfg_set wallet_fix "$2" ;; *) echo "用法: wallet-fix-auto on|off"; exit 1 ;; esac
        log "[·] Google Wallet 过检已设为 ${2}"
        if [ "${2:-}" = "on" ]; then
            auto_target_known_apps >/dev/null 2>&1
            hma_oss_autocfg force >/dev/null 2>&1
        fi
        echo "WALLET_FIX=${2}"
        ;;
    wallet-fix)
        # 立即应用 Wallet 过检：补齐 HMA 作用域 + TEESimulator 目标清单并回报状态。
        # PIF 缺失/过旧看 WALLET_PIF；服务端已标 auto，下次巡检/「一键安装」会装。
        auto_target_known_apps >/dev/null 2>&1
        hma_oss_autocfg force >/dev/null 2>&1
        wallet_status_fields
        echo "HMA_CFG=$(hma_cfg_state)"
        echo "HMA_SCOPE=$(hma_scope_list | tr '\n' ' ' | sed 's/^ *//; s/ *$//')"
        ;;
    ff-lspd-auto)
        case "${2:-}" in on|off) cfg_set ff_lspd_auto "$2" ;; *) echo "用法: ff-lspd-auto on|off"; exit 1 ;; esac
        log "[·] FuseFixer 自动配置已设为 ${2}"
        [ "${2:-}" = "on" ] && fusefixer_lspd_setup >/dev/null 2>&1
        echo "FF_LSPD_AUTO=$2"
        ;;
    detect-prep-auto)
        case "${2:-}" in on|off) cfg_set detect_prep_auto "$2" ;; *) echo "用法: detect-prep-auto on|off"; exit 1 ;; esac
        log "[·] 检测前预备开机执行已设为 ${2}"
        [ "${2:-}" = "on" ] && yypm_detect_prep >/dev/null 2>&1
        echo "DETECT_PREP_AUTO=$2"
        ;;
    susfs-auto)
        case "${2:-}" in on|off) cfg_set susfs_auto "$2" ;; *) echo "用法: susfs-auto on|off"; exit 1 ;; esac
        log "[·] SUSFS 自动加固已设为 ${2}"
        [ "${2:-}" = "on" ] && susfs_harden >/dev/null 2>&1
        echo "SUSFS_AUTO=$2"
        ;;
    latency-check)
        # v2.8.9 侧信道延迟自检（两路都测，只读测量，不动任何东西）：
        #   ① stat() 逐路径计时（v2.8.8）—— 叠层路径 vs 基线的延迟增量（µs 级）
        #   ② faccessat vs fchownat hook 计时（v2.8.9，看雪 288928 复刻）—— 内核
        #      hook 是否在 syscall 路径上暴露（ns 级 + 异常对计数 + PASS/FAIL）
        # 一路失败不拦另一路；side-check 可单测第二路
        latency_check
        side_check
        ;;
    side-check)
        # v2.8.9 侧信道自检之二单测：faccessat vs fchownat（latency-check 已包含本路）
        side_check
        ;;
    keybox-audit)
        # 密钥自检：本地 keybox 的 sha256/DeviceID/证书数 + 服务端算好的证书链与
        # 吊销结论。JSON 由 WebUI 解析，这里只负责搬运（见 common.sh 的 keybox_audit）。
        keybox_audit
        ;;
    anti-cheat-mode)
        # 设置实锤的处置方式：quarantine（隔离，可还原）/ delete（删除）。
        # 没有 off —— 反挂不开关，这是模块的立场。
        case "${2:-}" in
            quarantine|delete) cfg_set anti_cheat "$2"; echo "AC_MODE_SET=$2" ;;
            *) echo "AC_MODE_SET=bad" ;;
        esac
        ;;
    anti-cheat-scan)
        # 只读扫描，不动任何东西
        ac_scan
        ;;
    anti-cheat-apply)
        # 按 config 的 anti_cheat 执行（默认 warn，只警告不处理）
        ac_apply
        ;;
    sdk)
        # Android 版本与适配范围（只读）
        sdk_report
        ;;
    anti-cheat-lock-status)
        ac_lock_status
        ;;
    anti-cheat-decide-keep-module)
        # 用户选择：留下 yypm，删掉实锤挂模块
        ac_decide keep_module
        ;;
    anti-cheat-decide-keep-cheats)
        # 用户选择：保留游戏挂，yypm 删掉下载过的模块并卸载自己
        ac_decide keep_cheats
        ;;
    anti-cheat-unlock)
        # 手动解锁：仅在确认误报时用。下次扫描若仍有 warn 级命中会再次锁定。
        ac_lock_clear
        echo "AC_LOCKED=0"
        ;;
    anti-cheat-restore)
        # 把隔离区里的模块全部还原
        ac_restore
        ;;
    keybox-repair)
        # 一键修复：重新与服务端对齐（带验签），失败则回滚到本地池。
        # 修不了的那类（证书签发时间过早）由 WebUI 明确标注，不在这里假装能修。
        keybox_repair
        ;;
    apps-list)
        # 全部应用 + 本地化应用名 + LSPosed 模块标记（TSV，见 common.sh 的 apps_list）
        apps_list
        ;;
    apps-xposed)
        # 兜底模式下按需识别 LSPosed 模块（要扫 APK，慢）
        # 以前这里把 apps_xposed_scan 调了两次（一次计数、一次输出），等于把最慢的
        # 一步原封不动做了两遍 —— 本来就贴着 ksu.exec 的 20s 上限，翻倍后必然超时。
        xp=$(apps_xposed_scan 2>/dev/null)
        n=$(printf '%s\n' "$xp" | grep -c . 2>/dev/null)
        echo "APPS_XPOSED_COUNT=$n"
        printf '%s\n' '---XP-BEGIN---'
        printf '%s\n' "$xp"
        printf '%s\n' '---XP-END---'
        ;;
    apps-list-clear)
        # 清掉 appinfo 的图标缓存（改了隐藏状态后强制重新枚举）
        rm -rf "$TMP/appinfo.cache" "$APPINFO_ICON_DIR" 2>/dev/null
        echo "APPS_CACHE=CLEARED"
        ;;
    apps-diag)
        # 一键诊断：app_process 能不能起、dex 在不在、报什么错，全打出来
        apps_diag
        ;;
    target-txt)
        # 只读预览 TEESimulator / TrickyStore 的目标清单
        target_txt_show
        ;;
    target-txt-add)
        # 参数是 base64 编码的包名列表；只追加，不覆盖
        [ -n "${2:-}" ] || { echo "TT_ADD=FAIL(无内容)"; exit 1; }
        mkdir -p "$TMP" 2>/dev/null
        if ! echo "$2" | base64 -d > "$TMP/tt_in.txt" 2>/dev/null; then
            echo "TT_ADD=FAIL(base64 解码失败)"
            exit 1
        fi
        target_txt_add < "$TMP/tt_in.txt"
        echo "TT_COUNT=$(grep -cv '^[[:space:]]*$' "$TT_FILE" 2>/dev/null || echo 0)"
        ;;

    proc-scan)
        # 可疑进程诊断（只读）：列出命中可疑名的进程，不改系统任何东西
        suspicious_procs
        ;;
    cq-check)
        # 春秋 4.5.8 六项整改对照的只读自检：只输出 KEY=VALUE，不改任何东西。
        # WebUI 的「春秋 4.5.8 整改对照」卡片靠这些字段渲染。
        # ① keybox 已挂载且非空（26 项的前提）
        if [ -s "$KEYBOX_DEST" ]; then echo "CQ_KEYBOX=有"; else echo "CQ_KEYBOX=无"; fi
        # ② security_patch.txt 内容（多行压成一行；没有文件就是 无）
        if [ -f "$SP_FILE" ]; then
            cq_sp=$(grep -v '^[[:space:]]*#' "$SP_FILE" 2>/dev/null | grep -v '^[[:space:]]*$' | tr '\n' ' ' | sed 's/[[:space:]]*$//')
            echo "CQ_SP=${cq_sp:-无}"
        else
            echo "CQ_SP=无"
        fi
        # ③ 检测应用是否已在 TrickyStore 目标清单
        if [ -f "$TT_FILE" ] && { grep -qxF "com.chunqiunativecheck" "$TT_FILE" 2>/dev/null || grep -qxF "com.chunqiuna" "$TT_FILE" 2>/dev/null; }; then
            echo "CQ_TARGET=含春秋（真实包名 com.chunqiunativecheck 已进目标清单）"
        else
            echo "CQ_TARGET=不含"
        fi
        # ④ MT 管理器本体是否还装着
        cq_pm=$(pm_bin 2>/dev/null)
        if [ -n "$cq_pm" ] && "$cq_pm" path bin.mt.plus >/dev/null 2>&1; then
            echo "CQ_MT=已装 bin.mt.plus"
        else
            echo "CQ_MT=未装"
        fi
        # ⑤ 默认清理名单里还存在的落地目录数（MT2 / MT / MT 私有目录）
        cq_n=0
        for cq_p in $ABNORMAL_DEFAULT; do
            [ -e "$cq_p" ] && cq_n=$((cq_n + 1))
        done
        echo "CQ_MTDIR=$cq_n"
        # ⑥ 可疑进程数（复用 suspicious_procs，先抓完整输出再解析，避免管道并发）
        cq_procs=$(suspicious_procs)
        echo "CQ_PROC=$(printf '%s\n' "$cq_procs" | sed -n 's/^PROC_COUNT=//p' | head -1)"
        # ⑦ KSU 管理器家族（含 SukiSU Ultra / KSU Next / APatch 等）。只报状态、不自动处理：
        # 管理器是用户必需品；查询级隐藏对作用域检测器生效即可，应用保持可打开。
        cq_ksu=$(ksu_manager_pkg 2>/dev/null)
        if [ -n "$cq_ksu" ]; then
            echo "CQ_KSUAPP=已装 $cq_ksu"
        else
            echo "CQ_KSUAPP=未装"
        fi
        ;;
    detect-prep)
        # 一键「检测前预备」（v2.8.7，接替 cq-fix 并扩容）：
        #   名单同步进 HMA-OSS 配置（查询级隐藏）/ 安全补丁对齐 / 检测应用入目标清单 /
        #   停隐藏名单进程 + drop_caches（释放目录缓存）/ 非破坏式清痕迹 + 报告文件痕迹。
        # 立场不变：不卸载任何应用、不删任何有内容的目录或文件（只报告 + 指引）。
        echo "== 名单同步（HMA-OSS 查询级隐藏）=="
        hide_apps_sync
        echo "== 安全补丁级别对齐 =="
        ensure_security_patch || echo "[!] 安全补丁级别对齐失败（详见运行日志）"
        echo "== 检测应用加入 TrickyStore 目标清单 =="
        auto_target_known_apps || echo "[!] 目标清单追加失败（详见运行日志）"
        echo "== 环境收敛（停进程 + 清缓存 + 清痕迹）=="
        yypm_detect_prep guard
        log "[✓] 检测前预备一键执行完成"（守护：隐藏名单无障碍服务检测结束自动恢复）
        echo "DETECT_PREP=OK"
        ;;

    status|*)
        # v2.8.16：状态页要显示服务端「最后更新/选用的源/备用源/有效期」——
        # 这些来自 manifest。manifest 只在 fetch_keybox 时才落盘，平时是空的，
        # 于是整片显示「-」。这里带 5 分钟节流地补拉一次 6KB 清单（失败不影响状态输出）。
        _mstamp="$DATA_DIR/manifest.json"
        _mnow=$(date +%s)
        _mage=999999
        if [ -s "$_mstamp" ]; then
            _mts=$(stat -c %Y "$_mstamp" 2>/dev/null)
            case "$_mts" in ''|*[!0-9]*) _mts=0 ;; esac
            _mage=$(( _mnow - _mts ))
        fi
        if [ "$_mage" -gt 300 ]; then
            refresh_manifest_cache >/dev/null 2>&1 &
        fi
        echo_status
        ;;
esac
