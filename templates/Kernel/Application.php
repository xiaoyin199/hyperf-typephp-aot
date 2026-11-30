<?php

declare(strict_types=1);

namespace App\Kernel;

use Symfony\Component\Console\Application as SymfonyApplication;
use Symfony\Component\Console\Command\CompleteCommand;
use Symfony\Component\Console\Command\HelpCommand;
use Symfony\Component\Console\Command\ListCommand;

/**
 * AOT / 单文件分发专用控制台应用。
 *
 * Symfony 7.4 的 Application::getDefaultCommands() 会在构造 DumpCompletionCommand 时
 * 立即扫描 __DIR__ . '/../Resources/'；embedded-files 里的 __DIR__ 是构建机绝对路径，
 * 目标机不存在该目录会抛 UnexpectedValueException，整个命令启动失败。
 * 这里只保留 help/list/complete，去掉 dump-completion（分发环境用不到）。
 */
class Application extends SymfonyApplication
{
    protected function getDefaultCommands(): array
    {
        return [new HelpCommand(), new ListCommand(), new CompleteCommand()];
    }
}
