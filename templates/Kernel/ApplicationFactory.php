<?php

declare(strict_types=1);

namespace App\Kernel;

use Hyperf\Command\Annotation\Command;
use Hyperf\Contract\ConfigInterface;
use Hyperf\Di\Annotation\AnnotationCollector;
use Hyperf\Framework\ApplicationFactory as BaseApplicationFactory;
use Hyperf\Framework\Event\BootApplication;
use Psr\Container\ContainerInterface;
use Psr\EventDispatcher\EventDispatcherInterface;
use Symfony\Component\EventDispatcher\EventDispatcher as SymfonyEventDispatcher;

/**
 * 替换框架默认工厂，改用 App\Kernel\Application（去掉 dump-completion 命令）。
 * 其余逻辑与 Hyperf\Framework\ApplicationFactory::__invoke() 保持一致。
 */
class ApplicationFactory extends BaseApplicationFactory
{
    public function __invoke(ContainerInterface $container)
    {
        $eventDispatcher = null;
        if ($container->has(EventDispatcherInterface::class)) {
            $eventDispatcher = $container->get(EventDispatcherInterface::class);
            $eventDispatcher->dispatch(new BootApplication());
        }

        $config = $container->get(ConfigInterface::class);
        $commands = $config->get('commands', []);
        $annotationCommands = [];
        if (class_exists(AnnotationCollector::class) && class_exists(Command::class)) {
            $annotationCommands = array_keys(AnnotationCollector::getClassesByAnnotation(Command::class));
        }
        $commands = array_unique(array_merge($commands, $annotationCommands));

        $application = new Application();

        if ($config->get('symfony.event.enable', false)
            && $eventDispatcher !== null
            && class_exists(SymfonyEventDispatcher::class)
        ) {
            $application->setDispatcher(new SymfonyEventDispatcher($eventDispatcher));
        }

        $application->addCommands(
            array_map(
                fn ($command) => $this->pendingCommand($container->get($command)),
                $commands
            )
        );

        return $application;
    }
}
