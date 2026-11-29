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
        if ($version !== '' && $current !== $version) {
            // force：只读资源，版本变化时覆盖；config：用户可改，已存在则保留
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
                    if (! is_dir($dir)) {
                        mkdir($dir, 0755, true);
                    }
                    file_put_contents($dst, file_get_contents($src));
                }
            }
            file_put_contents($marker, $version);
        }
        foreach (['runtime/logs', 'runtime/container', 'public/attachment'] as $dir) {
            $path = $basePath . '/' . $dir;
            if (! is_dir($path)) {
                mkdir($path, 0755, true);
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
