<?php
/**
 * TypePHP AOT 编译入口。
 *
 * 逻辑与 bin/hyperf.php 保持一致，仅把全局可执行语句包裹进 main()，
 * 以满足 TypePHP bin 模式「全局作用域只允许声明」的约束。
 * vendor/ 与 config/ 不编译，在运行时通过 require 走内嵌 Zend 运行时加载。
 */
function main(int $argc, array $argv): void
{
    ini_set('display_errors', 'on');
    ini_set('display_startup_errors', 'on');
    ini_set('memory_limit', '1G');

    error_reporting(E_ALL);
    date_default_timezone_set('Asia/Shanghai');

    // 确保 Symfony Console / Hyperf 命令行能读到参数
    $_SERVER['argv'] = $argv;
    $_SERVER['argc'] = $argc;

    $exeDir = dirname(readlink('/proc/self/exe'));
    // --bundle 构建：资源清单被编入二进制，__DIR__ 按构建期路径命中内存表。
    $bundleManifest = __DIR__ . '/../build/bundle/manifest.php';
    $isBundle = is_file($bundleManifest);
    if ($isBundle) {
        // 单文件分发：exe 同级目录就是运行根（首次启动在此物化 config/public 等）
        $basePath = $exeDir;
    } elseif (file_exists($exeDir . '/config/container.php')) {
        // 分发模式：二进制同目录就是项目根（build-dist.sh 组装的 build/dist/）
        $basePath = $exeDir;
    } else {
        // 开发模式：二进制位于 <项目根>/build/ 下，项目根 = 上一级
        $basePath = dirname($exeDir);
    }

    // 注意：读取嵌入文件必须用 __DIR__（编译期固化 = 嵌入表的 key），
    // 写入/建目录用运行期 $basePath。普通构建没有清单，整段跳过。
    if ($isBundle) {
        /** @var array{version?: string, force?: string[], config?: string[]} $bundle */
        $bundle = require $bundleManifest;
        $marker = $basePath . '/.bundle-version';
        $version = (string) ($bundle['version'] ?? '');

        // 标记格式：{"version":"...","config":{"相对路径":"sha256"}}；兼容旧版纯版本字符串。
        // 记录 config 文件物化时的 hash，升级时才能区分“没改过（可安全覆盖）”和“本地改过（保留）”。
        $rawMarker = is_file($marker) ? trim((string) file_get_contents($marker)) : '';
        $decoded = $rawMarker === '' ? null : json_decode($rawMarker, true);
        if (is_array($decoded) && is_string($decoded['version'] ?? null)) {
            $state = $decoded;
            $legacyMarker = false;
        } else {
            $state = ['version' => $rawMarker, 'config' => []];
            $legacyMarker = $rawMarker !== '';
        }
        $current = (string) ($state['version'] ?? '');
        $recorded = is_array($state['config'] ?? null) ? $state['config'] : [];

        // 物化完整性校验：任一清单文件缺失（被误删/移动/只拷了部分目录）都必须补，
        // 不能只看 .bundle-version——否则标记命中但文件没了，启动会报缺文件。
        $missing = [];
        foreach (['force', 'config'] as $group) {
            foreach (($bundle[$group] ?? []) as $rel) {
                if (! is_file($basePath . '/' . $rel)) {
                    $missing[] = $rel;
                }
            }
        }
        $versionChanged = $version !== '' && $current !== '' && $current !== $version;
        $failed = [];
        $skipped = [];
        $backedUp = 0;
        if ($versionChanged || $missing !== []) {
            if ($missing !== []) {
                echo '检测到运行资源缺失 ' . count($missing) . ' 个，正在从二进制恢复...' . PHP_EOL;
            } else {
                echo "检测到新版本 {$version}，更新运行资源..." . PHP_EOL;
            }

            $write = function (string $rel) use ($basePath): bool {
                $dst = $basePath . '/' . $rel;
                $src = __DIR__ . '/../' . $rel;
                if (! is_file($src)) {
                    return true;
                }
                $dir = dirname($dst);
                if (! is_dir($dir) && ! mkdir($dir, 0755, true) && ! is_dir($dir)) {
                    return false;
                }
                $content = file_get_contents($src);
                return $content !== false && file_put_contents($dst, $content) !== false;
            };

            // force：只读资源，版本变化时全量覆盖，否则只补缺失。
            foreach (($bundle['force'] ?? []) as $rel) {
                if (! $versionChanged && ! in_array($rel, $missing, true)) {
                    continue;
                }
                if (! $write($rel)) {
                    $failed[] = $basePath . '/' . $rel . '（写入失败）';
                }
            }

            // config：缺失必补；版本变化时只覆盖“没被本地改过”的文件。
            foreach (($bundle['config'] ?? []) as $rel) {
                $dst = $basePath . '/' . $rel;
                $src = __DIR__ . '/../' . $rel;
                if (! is_file($src)) {
                    continue;
                }
                if (! is_file($dst)) {
                    if (! $write($rel)) {
                        $failed[] = $dst . '（写入失败）';
                    }
                    continue;
                }
                if (! $versionChanged) {
                    continue;
                }
                $embedded = file_get_contents($src);
                $localHash = hash_file('sha256', $dst);
                if ($embedded === false || $localHash === false) {
                    continue;
                }
                if ($localHash === hash('sha256', $embedded)) {
                    continue;
                }
                if ($legacyMarker) {
                    // 旧标记没有 hash 记录，无法判断是否改过：先备份再更新。
                    $backup = $basePath . '/.bundle-backup/' . ($current !== '' ? $current : 'legacy') . '/' . $rel;
                    $backupDir = dirname($backup);
                    if (! (is_dir($backupDir) || mkdir($backupDir, 0755, true)) || ! copy($dst, $backup)) {
                        $skipped[] = $rel . '（备份失败，未覆盖）';
                        continue;
                    }
                    ++$backedUp;
                } elseif (! isset($recorded[$rel]) || $recorded[$rel] !== $localHash) {
                    $skipped[] = $rel;
                    continue;
                }
                if (! $write($rel)) {
                    $failed[] = $dst . '（写入失败）';
                }
            }

            if ($failed !== []) {
                echo '恢复运行资源失败，请检查目录写权限：' . PHP_EOL
                    . ' - ' . implode(PHP_EOL . ' - ', $failed) . PHP_EOL;
                exit(1);
            }
            if ($backedUp > 0) {
                echo "旧版配置已更新 {$backedUp} 个，原文件备份在 .bundle-backup/{$current}/" . PHP_EOL;
            }
            if ($skipped !== []) {
                echo '以下配置存在本地修改，已保留（如需新版本请手动合并，或删除该文件后重启自动恢复）：' . PHP_EOL;
                foreach ($skipped as $rel) {
                    echo ' - ' . $rel . PHP_EOL;
                }
            }
        }

        // 记录本次运行时的 config hash（标记缺失但文件齐全时也会“认领”，不覆盖内容）。
        $hashes = [];
        foreach (($bundle['config'] ?? []) as $rel) {
            $dst = $basePath . '/' . $rel;
            if (! is_file($dst)) {
                continue;
            }
            $hash = hash_file('sha256', $dst);
            if (is_string($hash)) {
                $hashes[$rel] = $hash;
            }
        }
        if ($version !== '') {
            $payload = json_encode(['version' => $version, 'config' => $hashes], JSON_UNESCAPED_SLASHES);
            if (is_string($payload) && $payload !== $rawMarker
                && file_put_contents($marker, $payload) === false
            ) {
                echo "警告：无法写入 {$marker}，下次启动会重新校验运行资源" . PHP_EOL;
            }
        }
        foreach (['runtime/logs', 'runtime/container', 'public/attachment'] as $dir) {
            $path = $basePath . '/' . $dir;
            if (! is_dir($path) && ! mkdir($path, 0755, true) && ! is_dir($path)) {
                echo "启动失败：无法创建目录 {$path}，请检查写权限" . PHP_EOL;
                exit(1);
            }
        }
    }

    // --embed 构建：vendor 已写入二进制，dist 里没有 vendor 目录。embedded-files
    // 按构建期绝对路径索引，必须用编译期 __DIR__ 拼路径才能命中（运行期路径查不到）。
    // 普通构建仍走上面的运行时路径，两种包共用同一入口。
    $runtimeVendor = $basePath . '/vendor/autoload.php';
    $embeddedVendor = ! is_file($runtimeVendor);
    $vendorAutoload = $embeddedVendor ? __DIR__ . '/../vendor/autoload.php' : $runtimeVendor;

    $missing = [];
    $required = [
        '/config/container.php',
        '/.env',
        '/runtime/container/scan.cache',
        // Hyperf\Support\Composer 启动时读 lock/json 的 extra 加载 ConfigProvider
        '/composer.json',
        '/composer.lock',
    ];
    if (! $embeddedVendor) {
        // 完整源码/普通分包：保留原有的完整性检查
        $required = array_merge($required, ['/app', '/core']);
    }
    foreach ($required as $f) {
        if (! file_exists($basePath . $f)) {
            $missing[] = $f;
        }
    }
    if ($missing !== []) {
        echo "启动失败：在 {$basePath} 下缺少必需文件/目录：\n - "
            . implode("\n - ", $missing)
            . "\n请使用完整项目目录（或用 build-dist.sh 组装出的分发目录）运行。\n";
        exit(1);
    }

    define('BASE_PATH', $basePath);

    require $vendorAutoload;

    define('SWOOLE_HOOK_FLAGS', Hyperf\Engine\DefaultOption::hookFlags());

    Hyperf\Di\ClassLoader::init();
    /** @var Psr\Container\ContainerInterface $container */
    $container = require BASE_PATH . '/config/container.php';

    $application = $container->get(Hyperf\Contract\ApplicationInterface::class);
    $application->run();
}
