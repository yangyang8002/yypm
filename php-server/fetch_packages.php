<?php
/**
 * 第三方组件自动抓取（cron，由 update.sh 在 update.php 之前调用）。
 *
 * 按 package/sources.json 的定义，从上游 GitHub release 拉最新组件包：
 *   查询 release -> 匹配资产 -> 与状态文件比对（资产 URL 没变就跳过）
 *   -> 下载（加速器优先）-> 校验（模块必须有 module.prop；APK 必须是 PK 包且含 AndroidManifest）
 *   -> 原子落盘 package/ 目录
 * 之后 update.php 的 build_package_manifest 会统一算 sha256 + Ed25519 签名进清单。
 * 本脚本只负责「把对的文件放到目录里」，不碰清单。
 */

require __DIR__ . '/lib/packages.php';

// 测试可用 YYPM_TEST_CONFIG 指定替代配置（生产环境不传，行为不变）
$cfg = require(getenv('YYPM_TEST_CONFIG') ?: __DIR__ . '/config.php');
$dir = $cfg['package_dir'];
@mkdir($dir, 0755, true);

$sources = pkg_load_sources($dir);
if (!$sources) { exit(0); }

$stateFile = $dir . '/.sources-state.json';
$state = is_file($stateFile) ? (json_decode((string)@file_get_contents($stateFile), true) ?: []) : [];
$accel   = (string)($cfg['github_accel'] ?? '');
$timeout = (int)($cfg['timeout'] ?? 20);
$ts = '[' . date('Y-m-d H:i:s') . ']';

// ---- 组件更新检查节流（v2.8.18：24h -> 2h）----
// update.sh 由宝塔计划任务每 30 分钟跑一次。「查上游有没有新版」既不能太勤也不能太懒：
// ① 不能每 30 分钟全量查：GitHub 未认证 API 限流 60 次/小时，6 个源 × 48 次/天 = 288 次；
// ② 也不能一天一次：上游发版后要等一天才进清单。
// 策略：整批「查上游」每 component_check_hours（默认 2）小时一次；
//      下载失败时不受节流限制（state 里有 last_error 就下次 cron 立刻补）。
// 对齐：cron 在 :00/:30 触发，给 5 分钟容差 —— 否则 2h 档位会漂移成 2.5h
//      （如 00:30 检查完，02:30 差几秒没到期被跳过，03:00 才跑，此后每 2.5h 一轮）。
$intervalHours = max(1, (int)($cfg['component_check_hours'] ?? $cfg['daily_check_hours'] ?? 2));
$intervalSec   = $intervalHours * 3600;
$lastRunAt     = (int)($state['__meta']['checked_at'] ?? 0);
$elapsedSec    = $lastRunAt > 0 ? (time() - $lastRunAt) : PHP_INT_MAX;
$hasError      = false;
foreach ($state as $__k => $__v) {
    if (is_array($__v) && !empty($__v['error_count'])) { $hasError = true; break; }
}
if ($elapsedSec < $intervalSec - 300 && !$hasError) {
    echo "{$ts} 组件更新检查未到期（上次 " . date('Y-m-d H:i', $lastRunAt) . "，间隔 {$intervalHours}h），跳过\n";
    exit(0);
}
if ($hasError) echo "{$ts} 存在此前失败的组件，本轮强制重试\n";

foreach ($sources as $name => $src) {
    if ($name === '__meta') continue;          // 节流元数据，不是组件
    if (!is_array($src)) continue;
    // 两种源：github_release（查 GitHub release 资产）| update_json（标准 update.json）
    if (empty($src['github_release']) && empty($src['update_json'])) {
        if (!empty($src['update_from_package'])) continue;   // 由下面的「包内 updateJson」轮处理
        continue;
    }
    if (!preg_match('/^[A-Za-z0-9._-]+\.(zip|apk)$/', (string)$name)) {
        echo "{$ts} {$name}：文件名不合法，跳过\n";
        continue;
    }
    $type  = (($src['type'] ?? '') === 'apk') ? 'apk' : 'ksu-module';
    $asset = null;
    $relTag = '';

    if (!empty($src['update_json'])) {
        // ---- 标准 update.json 源（如 LSPosed：官方只发 lsposed.zip）----
        $uinfo = pkg_standard_update((string)$src['update_json'], $accel, $timeout);
        if ($uinfo === null) { echo "{$ts} {$name}：update.json 读取失败（" . $src['update_json'] . "）\n"; continue; }
        $relTag = $uinfo['version'] !== '' ? $uinfo['version'] : ('vc' . $uinfo['version_code']);
        $asset  = ['name' => basename(parse_url($uinfo['url'], PHP_URL_PATH) ?: $name), 'url' => $uinfo['url'], 'size' => 0];
    } else {
        // ---- GitHub release 资产源 ----
        $repo  = (string)$src['github_release'];
        $match = (string)($src['asset_match'] ?? '\\.zip$');
        $rel = pkg_github_latest($repo, $accel, $timeout);
        if ($rel === null) { echo "{$ts} {$name}：$repo release 查询失败\n"; continue; }
        $relTag = $rel['tag'];
        foreach ($rel['assets'] as $a) {
            if (preg_match('/' . str_replace('/', '\\/', $match) . '/', $a['name'])) { $asset = $a; break; }
        }
        if ($asset === null) { echo "{$ts} {$name}：{$relTag} 没有匹配资产\n"; continue; }
    }
    $updLabel = $relTag;
    $prev = $state[$name] ?? [];
    if (($prev['asset_url'] ?? '') === $asset['url'] && is_file($dir . '/' . $name)) {
        continue;   // 资产没变，且本地文件还在
    }

    echo "{$ts} {$name}：发现新版本 {$updLabel}，下载 {$asset['name']} <- {$asset['url']}\n";
    // 下载重试：http_get 内部是「每地址 3 次 × 加速+直连」；这里再套 rounds 轮退避（10s/30s）
    // —— 服务器夜间网络抖动很常见，一次拿下才算数。全部失败要留痕（download_fails）
    // 让 update.php 写进清单，WebUI/巡检能看到「这个组件已经连续拉不下来」。
    $rounds = max(1, (int)($cfg['package_download_rounds'] ?? 3));
    $bytes = false;
    for ($rd = 1; $rd <= $rounds; $rd++) {
        $bytes = http_get($asset['url'], $accel, max($timeout, 60), 3);
        if (is_string($bytes) && strlen($bytes) >= 100) break;
        if ($rd < $rounds) {
            $wait = $rd === 1 ? 10 : 30;
            echo "{$ts} {$name}：第 {$rd} 轮下载失败，{$wait}s 后重试\n";
            sleep($wait);
            $bytes = false;
        }
    }
    if (!is_string($bytes) || strlen($bytes) < 100) {
        echo "{$ts} {$name}：下载失败（已重试 {$rounds} 轮），保留旧包\n";
        $state[$name] = array_merge($prev, [
            'last_error'  => 'download failed',
            'error_at'    => date('Y-m-d H:i:s'),
            'error_count' => (int)($prev['error_count'] ?? 0) + 1,
            'want_url'    => $asset['url'],
            'want_tag'    => $updLabel,
        ]);
        continue;
    }

    $tmpFile = tempnam(sys_get_temp_dir(), 'ypkg');
    file_put_contents($tmpFile, $bytes);

    $ok = false;
    if ($type === 'apk') {
        $ok = substr($bytes, 0, 2) === 'PK' && strpos($bytes, 'AndroidManifest') !== false;
    } else {
        $meta = pkg_read_module_prop($tmpFile);
        $ok = $meta !== null;
        if ($ok) echo "{$ts} {$name}：模块 {$meta['id']} {$meta['version']}\n";
    }
    if (!$ok) { echo "{$ts} {$name}：校验失败，丢弃\n"; @unlink($tmpFile); continue; }

    if (!@rename($tmpFile, $dir . '/' . $name)) {
        @copy($tmpFile, $dir . '/' . $name);
        @unlink($tmpFile);
    }
    @chmod($dir . '/' . $name, 0644);
    $state[$name] = [
        'asset_url'  => $asset['url'],
        'tag'        => $updLabel,
        'sha256'     => hash('sha256', $bytes),
        'fetched_at' => time(),
    ];
    echo "{$ts} {$name}：已落盘（" . strlen($bytes) . " 字节）\n";
}

// ---- 兜底轮：从「包内 module.prop 的 updateJson」跟进（v2.8.15）----
// sources.json 里标了 update_from_package 的条目，本地已有包时不需要再配更新地址 ——
// 直接读包里 module.prop 的 updateJson 去查标准更新描述。上游换分发方式时
// （LSPosed 停更 GitHub -> 改发 lsposed.zip）我们这边一行配置都不用改。
foreach ($sources as $name => $src) {
    if (!is_array($src) || empty($src['update_from_package'])) continue;
    if (!preg_match('/^[A-Za-z0-9._-]+\.(zip|apk)$/', (string)$name)) continue;
    $local = $dir . '/' . $name;
    if (!is_file($local)) { echo "{$ts} {$name}：本地还没有包，无法从包内读取更新链接，跳过\n"; continue; }

    $uj = pkg_local_update_json($local);
    if ($uj === null) { echo "{$ts} {$name}：包内 module.prop 没有 updateJson，跳过\n"; continue; }

    $uinfo = pkg_standard_update($uj, $accel, $timeout);
    if ($uinfo === null) { echo "{$ts} {$name}：updateJson 读取失败（{$uj}）\n"; continue; }

    // 本地包版本（用来判断「真有必要更新吗」，避免上游 update.json 只改 changelog 也重下）
    $lmeta = pkg_read_module_prop($local);
    $lvc = (int)($lmeta['versionCode'] ?? 0);
    if ($uinfo['version_code'] > 0 && $lvc > 0 && $uinfo['version_code'] <= $lvc) {
        continue;   // 已是最新
    }

    $label = $uinfo['version'] !== '' ? $uinfo['version'] : ('vc' . $uinfo['version_code']);
    echo "{$ts} {$name}：包内 updateJson 发现新版本 {$label}（本地 " . ($lmeta['version'] ?? '?') . "），下载 {$uinfo['url']}\n";
    $rounds = max(1, (int)($cfg['package_download_rounds'] ?? 3));
    $bytes = false;
    for ($rd = 1; $rd <= $rounds; $rd++) {
        $bytes = http_get($uinfo['url'], $accel, max($timeout, 60), 3);
        if (is_string($bytes) && strlen($bytes) >= 100) break;
        if ($rd < $rounds) {
            $wait = $rd === 1 ? 10 : 30;
            echo "{$ts} {$name}：第 {$rd} 轮下载失败，{$wait}s 后重试\n";
            sleep($wait);
            $bytes = false;
        }
    }
    if (!is_string($bytes) || strlen($bytes) < 100) {
        echo "{$ts} {$name}：下载失败（已重试 {$rounds} 轮），保留旧包\n";
        $prevP = $state[$name] ?? [];
        $state[$name] = array_merge($prevP, [
            'last_error'  => 'download failed (updateJson)',
            'error_at'    => date('Y-m-d H:i:s'),
            'error_count' => (int)($prevP['error_count'] ?? 0) + 1,
            'want_url'    => $uinfo['url'],
            'want_tag'    => $label,
        ]);
        continue;
    }

    $tmpFile = tempnam(sys_get_temp_dir(), 'ypkg');
    file_put_contents($tmpFile, $bytes);
    $meta = pkg_read_module_prop($tmpFile);
    if ($meta === null) { echo "{$ts} {$name}：校验失败（无 module.prop），丢弃\n"; @unlink($tmpFile); continue; }

    // 防回退：新包 versionCode 必须大于本地
    $nvc = (int)($meta['versionCode'] ?? 0);
    if ($lvc > 0 && $nvc > 0 && $nvc < $lvc) {
        echo "{$ts} {$name}：包里 versionCode {$nvc} 低于本地 {$lvc}，拒收\n";
        @unlink($tmpFile); continue;
    }

    if (!@rename($tmpFile, $local)) { @copy($tmpFile, $local); @unlink($tmpFile); }
    @chmod($local, 0644);
    $state[$name] = [
        'asset_url'  => $uinfo['url'],
        'tag'        => $label,
        'sha256'     => hash('sha256', $bytes),
        'fetched_at' => time(),
        'via'        => 'updateJson',
    ];
    echo "{$ts} {$name}：已更新到 " . ($meta['version'] ?? $label) . "（" . strlen($bytes) . " 字节）\n";
}

$state['__meta'] = [
    'checked_at' => time(),
    'checked_human' => date('Y-m-d H:i:s'),
    'interval_h' => $intervalHours,
];
file_put_contents($stateFile, json_encode($state, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES));
echo "{$ts} 组件更新检查完成（间隔 {$intervalHours}h，下次约 " . date('Y-m-d H:i', time() + $intervalSec) . "）\n";
