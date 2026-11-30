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
        $current = is_file($marker) ? trim((string) file_get_contents($marker)) : '';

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
        if ($versionChanged || $missing !== []) {
            if ($missing !== []) {
                echo '检测到运行资源缺失 ' . count($missing) . ' 个，正在从二进制恢复...' . PHP_EOL;
            } else {
                echo "检测到新版本 {$version}，更新运行资源..." . PHP_EOL;
            }
            // force：只读资源，版本变化时覆盖；config：用户可改，已存在则保留
            $failed = [];
            foreach (['force' => true, 'config' => false] as $group => $overwrite) {
                foreach (($bundle[$group] ?? []) as $rel) {
                    $dst = $basePath . '/' . $rel;
                    if (! $overwrite && is_file($dst)) {
                        continue;
                    }
                    $src = __DIR__ . '/../' . $rel;
                    if (! is_file($src)) {
                        continue;
                    }
                    $dir = dirname($dst);
                    if (! is_dir($dir) && ! mkdir($dir, 0755, true) && ! is_dir($dir)) {
                        $failed[] = $dst . '（无法创建目录）';
                        continue;
                    }
                    $content = file_get_contents($src);
                    if ($content === false || file_put_contents($dst, $content) === false) {
                        $failed[] = $dst . '（写入失败）';
                    }
                }
            }
            if ($failed !== []) {
                echo '恢复运行资源失败，请检查目录写权限：' . PHP_EOL
                    . ' - ' . implode(PHP_EOL . ' - ', $failed) . PHP_EOL;
                exit(1);
            }
            if (file_put_contents($marker, $version) === false) {
                echo "警告：无法写入 {$marker}，下次启动会重新校验运行资源" . PHP_EOL;
            }
        } elseif ($version !== '' && $current !== $version) {
            // 标记缺失但清单文件齐全（如手工删了标记）：直接认领，不覆盖任何文件
            file_put_contents($marker, $version);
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
